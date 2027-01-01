import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3090: the groups, and the sets with their store.
@MainActor
final class ProcessColumnSetTests: XCTestCase {
    func testEveryColumnStandsInOneGroup() {
        let all = ProcessColumnGroup.allCases.flatMap(\.columns)
        XCTAssertEqual(all.count, ProcessColumn.allCases.count)
        XCTAssertEqual(Set(all), Set(ProcessColumn.allCases))
        for group in ProcessColumnGroup.allCases { XCTAssertFalse(group.columns.isEmpty, group.rawValue) }
        XCTAssertEqual(ProcessColumnGroup.process.columns.first, .name)
    }

    func testWhatHasNotTheShapeOfASetIsPassedOver() {
        let long = String(repeating: "x", count: 70)
        let stored: [Any] = [
            ["name": "Good", "columns": ["path", "from-the-future", "cpu", "path"]], "a text", 5, ["name": "No columns"], ["columns": ["cpu"]],
            ["name": " \n ", "columns": ["cpu"]], ["name": 7, "columns": ["cpu"]], ["name": "Not a list", "columns": "cpu"],
            ["name": "G\u{F6}OD", "columns": ["pid"]], ["name": "Mixed", "columns": ["cpu", 5] as [Any]], ["name": long, "columns": [String]()],
        ]
        let sets = ProcessColumnSet.sets(stored: stored)
        XCTAssertEqual(sets.map(\.name), ["Good", "Mixed", String(long.prefix(60))])
        XCTAssertEqual(sets.map(\.columns), [[.name, .path, .cpu], [.name, .cpu], [.name]])
        XCTAssertEqual(sets.first?.stored, ["path", "from-the-future", "cpu", "path"], "as it was stored")
        for damaged in [nil, "cpu", 5, ["name": "x"], Data()] as [Any?] { XCTAssertEqual(ProcessColumnSet.sets(stored: damaged), []) }
    }

    private func choice(_ sets: [ProcessColumnSet] = [], _ kept: @escaping ([ProcessColumnSet]) -> Void = { _ in }) -> (ProcessColumnChoice, ProcessInspectorModel) {
        let model = ProcessFeed().model(sets: sets, keepSets: kept)
        addTeardownBlock { @MainActor in model.stop() }
        return (model.choice, model)
    }
    private func save(_ choice: ProcessColumnChoice, _ name: String) {
        if choice.panel == nil { choice.askName() }
        choice.type(name)
        choice.save()
    }

    func testANameIsTrimmedAndNeverEmptyOrTooLong() {
        var kept: [[ProcessColumnSet]] = []
        let (choice, model) = choice { kept.append($0) }
        for empty in ["", "  \n\u{2028}"] {
            save(choice, empty)
            XCTAssertEqual(choice.note, "A set needs a name.")
        }
        save(choice, String(repeating: "x", count: 61))
        XCTAssertEqual(choice.note, "A name has at most 60 characters.")
        XCTAssertEqual(kept, [])
        choice.type("y")
        XCTAssertTrue(choice.note == nil, "typing takes the reason away")
        save(choice, "  " + String(repeating: "x", count: 60) + " ")
        XCTAssertTrue(choice.panel == nil)
        save(choice, " My\nset ")
        XCTAssertEqual(choice.sets.map(\.name), [String(repeating: "x", count: 60), "My set"], "in the order they were made")
        XCTAssertEqual(choice.sets.last?.columns, model.columns)
        XCTAssertEqual(kept.count, 2)
        choice.save()
        XCTAssertEqual(kept.count, 2, "no panel, no set")
    }

    func testTheSameNameReplacesAfterASecondPress() {
        let old = [ProcessColumnSet(name: "Caf\u{E9}", stored: ["cpu", "from-the-future"]), ProcessColumnSet(name: "Other", stored: ["later"])]
        var kept: [[ProcessColumnSet]] = []
        let (choice, model) = choice(old) { kept.append($0) }
        model.show([.path, .pid])
        save(choice, "CAFE")
        XCTAssertTrue(choice.isReplacing)
        XCTAssertEqual(choice.note, "There is a set \u{201C}Caf\u{E9}\u{201D} already. Replace it?")
        choice.type("other")
        XCTAssertFalse(choice.isReplacing, "the question was about another name")
        choice.save()
        XCTAssertEqual(kept, [])
        choice.type("CAFE")
        choice.save()
        choice.save()
        let new = ProcessColumnSet(name: "CAFE", stored: ["name", "path", "pid"], look: ProcessColumnSetLook())
        XCTAssertEqual(kept, [[new, old[1]]], "in its place")
        choice.askName()
        XCTAssertFalse(choice.isReplacing)
        XCTAssertEqual(choice.name, "")
    }

    func testAtMostFiftySets() {
        let full = (1...50).map { ProcessColumnSet(name: "Set \($0)", stored: ["cpu"]) }
        let (choice, _) = choice(full)
        save(choice, "One more")
        XCTAssertEqual(choice.note, "There are 50 sets already. Remove one first.")
        XCTAssertEqual(choice.sets, full)
        save(choice, "set 7")
        choice.save()
        XCTAssertEqual(choice.sets.count, 50, "replacing is no new one")
        XCTAssertEqual(choice.sets.dropFirst(6).first?.columns, ProcessColumn.usual)
        choice.remove(full[0])
        save(choice, "One more")
        XCTAssertEqual(choice.sets.last?.name, "One more")
        XCTAssertEqual(choice.sets.count, 50)
    }

    /// Through the window's own store.
    func testAColumnOfANewerVersionStaysInTheStore() {
        let key = "processInspectorColumnSets", before = Preferences.defaults.object(forKey: key)
        let columns = Preferences.defaults.object(forKey: "processInspectorColumns")
        defer {
            Preferences.defaults.set(before, forKey: key)
            Preferences.defaults.set(columns, forKey: "processInspectorColumns")
        }
        func stored() -> [[String]] { (Preferences.defaults.object(forKey: key) as? [[String: Any]] ?? []).compactMap { $0["columns"] as? [String] } }
        Preferences.defaults.set([["name": "Newer", "columns": ["from-the-future", "threads"]], ["name": "Old", "columns": ["cpu"]], "damaged"] as [Any], forKey: key)
        let model = ProcessInspectorWindow().makeModel()        // never started: it reads no real process
        XCTAssertEqual(model.choice.sets.map(\.name), ["Newer", "Old"])
        model.choice.sets.first.map { model.show($0.columns) }
        XCTAssertEqual(model.columns, [.name, .threads])
        save(model.choice, "Mine")
        XCTAssertEqual(stored(), [["from-the-future", "threads"], ["cpu"], ["name", "threads"]])
        model.choice.sets.dropFirst().first.map { model.choice.remove($0) }
        XCTAssertEqual(stored(), [["from-the-future", "threads"], ["name", "threads"]])
        XCTAssertEqual(Preferences.processInspectorColumnSets.map(\.name), ["Newer", "Mine"])
        model.stop()
        model.choice.sets.first.map { model.choice.remove($0) }
        model.choice.askName()
        XCTAssertTrue(model.choice.panel == nil)
        XCTAssertEqual(stored().count, 2, "a closed window keeps nothing")
    }
}

/// A drag of a row, over a pasteboard of its own.
@MainActor final class RowDrag: NSObject, @preconcurrency NSDraggingInfo {
    let draggingPasteboard: NSPasteboard, draggingSource: Any?
    init(_ board: NSPasteboard, from source: Any?) { (draggingPasteboard, draggingSource) = (board, source) }
    var draggingLocation: NSPoint { .zero }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .move }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions, for view: NSView?, classes classArray: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}

private extension ProcessPickRow {
    var column: ProcessColumn? { id.flatMap(ProcessColumn.init) }
}

/// #3090: the panels in the window's whole view, which is never ordered in.
@MainActor
final class ProcessColumnChooserTests: XCTestCase {
    @MainActor private final class Stage {
        let feed = ProcessFeed([fakeProcess(1), fakeProcess(2)]), model: ProcessInspectorModel, window: NSWindow
        var kept: [[ProcessColumn]] = []
        var choice: ProcessColumnChoice { model.choice }

        init(still: Bool, size: NSSize, columns: [ProcessColumn]) async {
            var keep: ([ProcessColumn]) -> Void = { _ in }
            model = feed.model(columns: columns, keepColumns: { keep($0) })
            window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
            keep = { [unowned self] in kept.append($0) }
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: ProcessInspectorView(model: model).environment(\._accessibilityReduceMotion, still))
            window.contentView?.layoutSubtreeIfNeeded()
            model.start()
            await eventually("first") { feed.waits.count == 1 }
            await settle()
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
        var table: ProcessNSTableView? { views(ProcessNSTableView.self).first }
        func field(_ label: String) -> NSTextField? { views(NSTextField.self).first { $0.isEditable && $0.accessibilityLabel() == label } }
        func list(_ label: String) -> ProcessPickTable? { views(ProcessPickTable.self).first { $0.accessibilityLabel() == label } }
        var all: ProcessPickTable? { list("All columns") }
        var order: ProcessPickTable? { list("Shown columns in their order") }
        func hasKeys(_ field: NSTextField?) -> Bool { field != nil && (window.firstResponder as? NSTextView)?.delegate === field }
    }

    private func stage(still: Bool = false, size: NSSize = NSSize(width: 980, height: 640), columns: [ProcessColumn] = ProcessColumn.usual) async -> Stage {
        let s = await Stage(still: still, size: size, columns: columns)
        addTeardownBlock { @MainActor in s.model.stop(); s.window.contentView = nil }
        return s
    }
    private func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: code))
    }
    private func row(_ table: NSTableView, _ text: String) -> Int {
        (0..<table.numberOfRows).first { (table.view(atColumn: 0, row: $0, makeIfNecessary: true) as? ProcessPickCell)?.label.stringValue == text } ?? -1
    }

    func testTheRowsOfTheLeftList() {
        let all = ProcessPickRow.all(ProcessColumn.usual, filter: " ")
        XCTAssertEqual(all.compactMap(\.column), ProcessColumnGroup.allCases.flatMap(\.columns))
        XCTAssertEqual(all.filter { $0.column == nil }.map(\.text), ProcessColumnGroup.allCases.map(\.rawValue))
        XCTAssertEqual(all.filter { $0.isShown == true }.compactMap(\.column).count, 8)
        XCTAssertEqual(all.first { $0.column == .cpuOfMac }?.spoken, "CPU, shown")
        XCTAssertEqual(all.first { $0.column == .nice }?.spoken, "Nice value, hidden")
        let found = ProcessPickRow.all([.name], filter: "W\u{E4}keups")
        XCTAssertEqual(found.map(\.text), ["Energy", "Wakeups per second"])
        XCTAssertEqual(ProcessPickRow.all([.name], filter: "signing").compactMap(\.column), ProcessColumnGroup.signing.columns, "by its group")
        XCTAssertEqual(ProcessPickRow.all([.name], filter: "zzz").map(\.text), ["No column fits"])
    }

    /// In the smallest window too, with both values of Reduce Motion.
    func testItOpensWithTheKeysAndEscapeGivesThemBack() async throws {
        for (still, size) in [(false, NSSize(width: 980, height: 640)), (true, NSSize(width: 560, height: 360))] {
            let s = await stage(still: still, size: size)
            s.choice.openChooser()
            await eventually("the filter has the keys") { s.hasKeys(s.field("Find a column")) }
            await s.settle()
            let all = try XCTUnwrap(s.all), order = try XCTUnwrap(s.order), host = try XCTUnwrap(s.window.contentView)
            for list in [all, order] {
                let frame = try XCTUnwrap(list.enclosingScrollView).convert(list.enclosingScrollView?.bounds ?? .zero, to: nil)
                XCTAssertTrue(host.bounds.contains(frame), "\(frame)")
                XCTAssertGreaterThan(frame.height, 60)
                XCTAssertGreaterThan(frame.width, 150)
            }
            XCTAssertEqual(s.table?.acceptsFirstResponder, false)
            XCTAssertEqual(s.field("Search processes")?.acceptsFirstResponder, false)
            XCTAssertTrue(s.window.makeFirstResponder(all))
            all.keyDown(with: try key(53))
            XCTAssertTrue(s.choice.panel == nil)
            await s.settle()
            XCTAssertTrue(s.window.firstResponder === s.table)
            XCTAssertTrue(s.all == nil)
            XCTAssertEqual(s.field("Search processes")?.acceptsFirstResponder, true)
        }
    }

    func testTicksByKeyAndByClickAreLiveAndSaid() async throws {
        let s = await stage()
        s.choice.openChooser()
        await s.settle()
        let all = try XCTUnwrap(s.all), nice = row(all, "Nice value")
        XCTAssertGreaterThan(nice, 0)
        all.scrollRowToVisible(nice)
        await s.settle()
        all.selectRowIndexes([nice], byExtendingSelection: false)
        all.keyDown(with: try key(49))
        XCTAssertEqual(s.model.columns.last, .nice)
        XCTAssertEqual(s.table?.tableColumns.last?.identifier.rawValue, "nice", "at once in the table behind it")
        XCTAssertEqual(s.feed.said.last, "Nice value, 9 of 9")
        await s.settle()
        let cell = try XCTUnwrap(all.view(atColumn: 0, row: nice, makeIfNecessary: false) as? ProcessPickCell)
        XCTAssertEqual(cell.tick.state, .on)
        XCTAssertEqual(all.selectedRow, nice)
        XCTAssertEqual(all.rowView(atRow: nice, makeIfNecessary: false)?.accessibilityLabel(), "Nice value, shown")
        cell.tick.performClick(nil)
        XCTAssertFalse(s.model.columns.contains(.nice))
        XCTAssertEqual(s.feed.said.last, "Nice value hidden")
        await s.settle()
        XCTAssertEqual(cell.tick.state, .off, "the same cell")
        let name = row(all, "Name")
        XCTAssertEqual((all.view(atColumn: 0, row: name, makeIfNecessary: true) as? ProcessPickCell)?.tick.isEnabled, false)
        all.selectRowIndexes([name], byExtendingSelection: false)
        let said = s.feed.said.count
        all.keyDown(with: try key(49))
        XCTAssertEqual(s.model.columns, ProcessColumn.usual)
        XCTAssertEqual(s.feed.said.count, said)
        XCTAssertEqual(all.delegate?.tableView?(all, shouldSelectRow: 0), false, "a heading")
        all.selectRowIndexes([row(all, "Disk write rate")], byExtendingSelection: false)
        for _ in 0..<10 { all.keyDown(with: try key(125)) }        // #3507: the six of the network lie between
        XCTAssertEqual(all.selectedRow, row(all, "Wakeups per second"), "over the headings")
    }

    func testTheOrderByKeysButtonsAndDragging() async throws {
        let s = await stage(columns: ProcessColumn.texts)
        s.choice.openChooser()
        await s.settle()
        let order = try XCTUnwrap(s.order), reads = s.feed.reads
        XCTAssertTrue(s.choice.step(1) == nil && s.choice.step(-1) == nil, "nothing is picked")
        order.selectRowIndexes([0], byExtendingSelection: false)
        XCTAssertEqual(s.choice.picked, .name)
        XCTAssertTrue(s.choice.step(1) == nil, "the name stays")
        order.selectRowIndexes([1], byExtendingSelection: false)
        XCTAssertEqual(s.choice.picked, .pid)
        XCTAssertTrue(s.choice.step(-1) == nil, "nothing goes before the name")
        XCTAssertTrue(order.performKeyEquivalent(with: try key(125, .command)))
        XCTAssertEqual(s.model.columns, [.name, .cpu, .pid, .memory, .disk, .user])
        XCTAssertEqual(s.feed.said.last, "PID, 3 of 6")
        await s.settle()
        XCTAssertEqual(order.selectedRow, 2, "the picked one stays picked")
        XCTAssertEqual(order.rowView(atRow: 2, makeIfNecessary: true)?.accessibilityLabel(), "PID, 3 of 6")
        s.choice.move(by: 1)
        XCTAssertTrue(order.performKeyEquivalent(with: try key(126, .command)))
        XCTAssertEqual(s.model.columns, [.name, .cpu, .pid, .memory, .disk, .user])
        await s.settle()

        let source = try XCTUnwrap(order.dataSource), board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(source.tableView?(order, pasteboardWriterForRow: 0) == nil, "the name is not dragged")
        func drag(_ from: Int, _ to: Int, source other: Any? = nil) -> Bool {
            guard let item = source.tableView?(order, pasteboardWriterForRow: from) else { return false }
            board.clearContents()
            board.writeObjects([item])
            let drag = RowDrag(board, from: other ?? order)
            guard source.tableView?(order, validateDrop: drag, proposedRow: to, proposedDropOperation: .above) == .move else { return false }
            return source.tableView?(order, acceptDrop: drag, row: to, dropOperation: .above) ?? false
        }
        XCTAssertFalse(drag(2, 0), "not before the name")
        XCTAssertFalse(drag(2, 3, source: NSTableView()), "from elsewhere")
        XCTAssertTrue(drag(1, 6))
        XCTAssertEqual(s.model.columns, [.name, .pid, .memory, .disk, .user, .cpu])
        await s.settle()
        XCTAssertTrue(drag(5, 1))
        XCTAssertEqual(s.model.columns, [.name, .cpu, .pid, .memory, .disk, .user])
        XCTAssertEqual(s.table?.tableColumns.map(\.identifier.rawValue), s.model.columns.map(\.rawValue))
        XCTAssertEqual(s.feed.reads, reads, "a move reads nothing")
    }

    func testUndoAndTheUsualOnes() async {
        let s = await stage()
        s.model.show([.name, .path, .cpu])
        s.choice.openChooser()
        XCTAssertFalse(s.choice.canUndo)
        s.choice.tick(.nice)
        s.choice.move(.cpu, to: 1)
        s.model.show(ProcessColumn.usual)
        XCTAssertTrue(s.choice.canUndo)
        let kept = s.kept.count
        s.choice.undo()
        XCTAssertEqual(s.model.columns, [.name, .path, .cpu])
        XCTAssertEqual(s.kept.count, kept + 1)
        XCTAssertFalse(s.choice.canUndo)
        s.choice.tick(.cpu)
        s.choice.close()
        s.choice.openChooser()
        XCTAssertFalse(s.choice.canUndo, "from the opening on")
    }

    func testATickWhilePausedReadsWhenItGoesOn() async {
        let s = await stage()
        s.model.togglePause()
        s.choice.openChooser()
        s.choice.tick(.threads)
        await s.settle()
        XCTAssertEqual(s.feed.reads, 1)
        XCTAssertEqual(s.kept.last?.last, .threads)
        s.model.togglePause()
        await eventually("on") { s.feed.waits.count == 2 }
        XCTAssertEqual(s.feed.asked.last, [.task, .coalitions])
    }

    func testTheNameIsAskedInTheWindow() async throws {
        let s = await stage()
        s.choice.askName()
        await eventually("the field has the keys") { s.hasKeys(s.field("Name of the set")) }
        let field = try XCTUnwrap(s.field("Name of the set"))
        field.stringValue = "Mine"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
        XCTAssertEqual(s.choice.name, "Mine")
        _ = field.sendAction(field.action, to: field.target)
        XCTAssertEqual(s.choice.sets.map(\.name), ["Mine"])
        await s.settle()
        XCTAssertTrue(s.field("Name of the set") == nil)
        XCTAssertTrue(s.window.firstResponder === s.table)
    }

    func testTheWindowClosesWithTheChooserOpen() async throws {
        let feed = ProcessFeed([fakeProcess(1)]), w = ProcessInspectorWindow()
        var kept = ProcessColumn.usual
        w.present = { _ in }
        w.rememberFrame = { _ in }
        w.isCovered = { _ in false }
        w.makeModel = { feed.model(columns: kept, keepColumns: { kept = $0 }) }
        w.extLive = true
        w.show()
        await eventually("first") { feed.waits.count == 1 }
        weak var first: ProcessInspectorModel?
        first = w.model
        w.model?.choice.openChooser()
        w.window?.contentView?.layoutSubtreeIfNeeded()
        w.model?.choice.tick(.path)
        w.window?.close()
        XCTAssertTrue(first?.choice.panel == nil)
        first?.choice.tick(.nice)
        XCTAssertEqual(kept, ProcessColumn.usual + [.path], "what was chosen is kept, and nothing after it")
        await eventually("no model is left") { first == nil }
        w.show()
        XCTAssertEqual(w.model?.columns, ProcessColumn.usual + [.path])
        XCTAssertTrue(w.model?.choice.panel == nil)
        w.window?.close()
    }

    /// Tab goes round in a panel, in the window the app builds. #3151: the buttons are stops too.
    func testTabGoesRoundInAPanel() async throws {
        let feed = ProcessFeed([fakeProcess(1)]), w = ProcessInspectorWindow()
        w.present = { _ in }
        w.rememberFrame = { _ in }
        w.isCovered = { _ in false }
        w.makeModel = { feed.model() }
        w.extLive = true
        w.show()
        defer { w.window?.close() }
        await eventually("first") { feed.waits.count == 1 }
        let window = try XCTUnwrap(w.window), choice = try XCTUnwrap(w.model?.choice)
        func who() -> String {
            ((window.firstResponder as? NSTextView)?.delegate as? NSView ?? window.firstResponder as? NSView)?.accessibilityLabel() ?? "nobody"
        }
        func tab(_ flags: NSEvent.ModifierFlags = []) throws {
            let text = flags.isEmpty ? "\t" : "\u{19}"
            window.firstResponder?.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: 48)))
        }
        for (open, stops) in [(choice.openChooser, ["Find a column", "All columns", "Shown columns in their order", "Done"]),
                              (choice.askName, ["Name of the set", "Cancel", "Save"])] {
            open()
            await eventually("the field has the keys") { window.contentView?.layoutSubtreeIfNeeded(); return who() == stops[0] }
            for flags in [[], .shift] as [NSEvent.ModifierFlags] {
                var seen: Set<String> = [], order: [String] = []
                for _ in 0..<(2 * stops.count + 2) {
                    try tab(flags)
                    seen.insert(who())
                    order.append(who())
                }
                XCTAssertTrue(seen.isSuperset(of: stops), "\(order)")
            }
            choice.close()
            window.contentView?.layoutSubtreeIfNeeded()
        }
    }
}
