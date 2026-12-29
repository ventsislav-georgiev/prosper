import AppKit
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
private let secret = ["tool", "--token=hunter2"]

/// The programs of this Mac as the window reads them itself: given, and held back while `held`.
private final class OwnReading: @unchecked Sendable {
    private let lock = NSLock()
    private var _rows: [ProcessRow], _held = false, _reads = 0, _running = 0
    init(_ rows: [ProcessRow]) { _rows = rows }
    var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
    var reads: Int { lock.withLock { _reads } }
    var running: Int { lock.withLock { _running } }
    func read() async -> [ProcessRow]? {
        lock.withLock { (_reads, _running) = (_reads + 1, _running + 1) }
        while held { try? await Task.sleep(for: .milliseconds(1)) }
        return lock.withLock { _running -= 1; return _rows }
    }
}

/// #3169: the entries of the window, without the window. Nothing runs, no Finder is asked and nothing is spoken.
@MainActor
final class ProcessNoteListTests: XCTestCase {
    @MainActor private final class Rig {
        let store: ProcessNoteStore, model: ProcessNoteList
        var went: [Int32] = [], why: String?, tell: ((String) -> Void)?, revealed: [String] = [], spoken: [String] = []
        init(_ store: ProcessNoteStore, read: @escaping @Sendable () async -> [ProcessRow]? = { nil }, arguments: @escaping @Sendable (ProcessIdentity) -> [String]? = { _ in nil }) {
            self.store = store
            model = ProcessNoteList(store: store, read: read, arguments: { id in arguments(id).map { .given(ProcessArguments($0)) } ?? .not(.refused) })
            model.goToProgram = { [unowned self] pid, tell in went.append(pid); self.tell = tell; return why }
            model.reveal = { [unowned self] in revealed.append($0.path) }
            model.announce = { [unowned self] in spoken.append($0) }
        }
        var list: PlainList { model.list }
        var names: [String] { list.visible.compactMap { $0.cells.first?.text } }
        func row(_ name: String) throws -> PlainListRow { try XCTUnwrap(list.visible.first { $0.cells.first?.text == name }) }
        func choose(_ names: String...) { list.selection = Set(list.visible.filter { names.contains($0.cells.first?.text ?? "") }.map(\.id)) }
        func hint(_ name: String) throws -> String { try XCTUnwrap(list.openingHint?([row(name)])) }
    }
    private func three() -> ProcessNoteStore {
        let store = ProcessNoteStore(file: nil)
        put(store, note("/opt/c", nil, "third", .red), note("/opt/a", nil, "first"), note("/opt/b", nil, "", .blue, collapsed: true))
        return store
    }

    // MARK: what is shown

    func testARowSaysEverythingButTheArguments() throws {
        let store = ProcessNoteStore(file: nil)
        put(store, note("/opt/tool", secret, "Answers\nthe \u{202E}shop\u{7}", .orange, collapsed: true), note("/opt/x/api\u{200F}s", nil, "<b>https://example.com</b>"))
        let r = Rig(store), one = try r.row("tool"), other = try XCTUnwrap(r.list.visible.first)
        XCTAssertEqual(one.cells.map(\.text), ["tool", "Orange", "Answers the  shop", "Yes", "", "Only these", "/opt/tool"])
        XCTAssertEqual(one.cells[2].hint, "Answers\nthe  shop", "the tooltip has its lines and no other sign")
        XCTAssertEqual(other.cells.map(\.text), ["api s", "", "<b>https://example.com</b>", "", "", "Any", "/opt/x/api s"])
        XCTAssertEqual(other.path, "/opt/x/api\u{200F}s", "to copy as it is")
        let all = r.list.rows.flatMap { row in [row.id, row.spoken, row.words, row.path ?? "", row.program ?? ""] + row.cells.flatMap { [$0.text, $0.hint ?? "", $0.whole ?? ""] } }
        let menu = r.list.items?([one]) ?? [], hint = try r.hint("tool")
        XCTAssertFalse((all + menu.flatMap { [$0.title, $0.toolTip ?? ""] } + [hint]).contains { $0.contains("hunter2") || $0.contains("--token") })
        for (wanted, found) in [("hunter2", 0), ("TOOL", 1), ("shop answers", 1), ("/opt/x", 1), ("orange", 0), ("opt", 2)] {
            r.list.filter = wanted
            XCTAssertEqual(r.list.visible.count, found, wanted)
        }
        r.model.remove([one])
        r.model.undo()
        XCTAssertFalse((r.spoken + [r.model.said ?? "", r.model.status]).contains { $0.contains("hunter2") })
        XCTAssertEqual(store.notes.note(.init(path: "/opt/tool", arguments: secret))?.comment, "Answers\nthe \u{202E}shop\u{7}")
    }

    func testAColourOfANewerVersionHasItsName() throws {
        let store = ProcessNoteStore(file: nil)
        var odd = note("/opt/odd")
        odd.highlight = "teal"
        put(store, odd, note("/opt/red", nil, "", .red), note("/opt/purple", nil, "", .purple), note("/opt/none", nil, "x"))
        let r = Rig(store)
        XCTAssertEqual(try r.row("odd").cells[1].text, "teal")
        r.list.click("highlight")
        XCTAssertEqual(r.names, ["red", "purple", "odd", "none"], "in the order of the menu, what has none last")
    }

    func testAnEntryChangedElsewhereIsThereAtOnceAndTheChoiceStays() throws {
        let r = Rig(three())
        XCTAssertEqual(r.names, ["a", "b", "c"])
        XCTAssertEqual(r.model.status, "3 entries")
        r.choose("b")
        let chosen = r.list.selection
        put(r.store, note("/opt/b", nil, "now with a comment", .green), note("/opt/0", nil, "new"))
        XCTAssertEqual(r.names, ["0", "a", "b", "c"])
        XCTAssertEqual(try r.row("b").cells[2].text, "now with a comment")
        XCTAssertEqual(r.list.selection, chosen)
        put(r.store, note("/opt/b"))
        XCTAssertEqual(r.names, ["0", "a", "c"])
        XCTAssertTrue(r.list.selection.isEmpty && r.model.undoLine == nil, "removed elsewhere: not this window's to bring back")
        r.model.stop()
        put(r.store, note("/opt/z", nil, "late"))
        XCTAssertEqual(r.names, ["0", "a", "c"], "closed")
    }

    // MARK: remove and undo

    func testRemoveOneSeveralAllAndTakeThemBackOneAfterTheOther() throws {
        let r = Rig(three()), before = Set(r.store.notes.all.map(\.comment))
        r.choose("b")
        r.list.onDelete?()
        XCTAssertEqual(r.names, ["a", "c"])
        XCTAssertEqual(r.model.undoLine, "1 entry removed.")
        XCTAssertEqual(r.list.selection, [try r.row("c").id], "the keys go on at the next one")
        r.choose("a", "c")
        r.list.onDelete?()
        XCTAssertTrue(r.store.notes.all.isEmpty && r.names.isEmpty && r.model.status.isEmpty)
        XCTAssertEqual(r.model.undoLine, "2 entries removed.")
        r.list.onDelete?()
        XCTAssertEqual(r.model.removed.count, 2, "nothing is chosen")
        put(r.store, note("/opt/other", nil, "another change"))
        XCTAssertTrue(r.model.undo())
        XCTAssertEqual(r.names, ["a", "c", "other"])
        XCTAssertEqual(r.model.said, "2 entries are back.")
        XCTAssertEqual(r.list.selection.count, 2)
        XCTAssertEqual(r.model.undoLine, "1 entry removed.")
        XCTAssertTrue(r.model.undo())
        XCTAssertEqual(r.store.notes.note(.init(path: "/opt/b")), note("/opt/b", nil, "", .blue, collapsed: true))
        XCTAssertEqual(Set(r.store.notes.all.map(\.comment)), before.union(["another change"]))
        XCTAssertFalse(r.model.undo())
        XCTAssertTrue(r.model.undoLine == nil)
    }

    func testFieldsOfANewerVersionComeBack() throws {
        let file = tempDir().appendingPathComponent("notes.json")
        let json = #"{"version":1,"notes":[{"path":"/opt/a","comment":"one","later":{"x":[1,2]},"highlight":"teal"},{"path":"/opt/b","comment":"two"}]}"#
        try Data(json.utf8).write(to: file)
        func stored() throws -> [NSDictionary] { try XCTUnwrap((JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? NSDictionary)?["notes"] as? [NSDictionary]) }
        let r = Rig(ProcessNoteStore(file: file)), before = try stored()
        r.model.remove([try r.row("a")])
        XCTAssertEqual(try stored().count, 1)
        r.model.undo()
        XCTAssertEqual(Set(try stored()), Set(before))
    }

    func testWhatCameAnewMeanwhileStays() throws {
        let r = Rig(three())
        r.model.remove(r.list.visible)
        put(r.store, note("/opt/a", nil, "newer"))
        XCTAssertTrue(r.model.undo())
        XCTAssertEqual(r.store.notes.note(.init(path: "/opt/a"))?.comment, "newer")
        XCTAssertEqual(r.names, ["a", "b", "c"])
        XCTAssertEqual(r.model.said, "2 entries are back. 1 entry was made anew meanwhile, and the new one stays.")
        XCTAssertTrue(r.model.removed.isEmpty)
    }

    func testAtTheLimitWhatDoesNotFitWaits() throws {
        let store = ProcessNoteStore(file: nil)
        XCTAssertNil(store.change { $0.set((0..<ProcessNoteStore.most).map { note("/opt/\($0)", nil, "x") }); return nil })
        let r = Rig(store)
        r.model.remove(Array(r.list.visible.prefix(3)))
        put(store, note("/new/1", nil, "x"), note("/new/2", nil, "x"))
        XCTAssertTrue(r.model.undo())
        XCTAssertEqual(store.notes.all.count, ProcessNoteStore.most)
        XCTAssertEqual(r.model.said, "1 entry is back. 2 entries could not come back: \(ProcessNoteStore.full) Then undo again.")
        XCTAssertEqual(r.model.undoLine, "2 entries removed.")
        XCTAssertTrue(r.model.undo())
        XCTAssertEqual(r.model.undoLine, "2 entries removed.", "still full: they are kept")
        put(store, note("/new/1"), note("/new/2"))
        XCTAssertTrue(r.model.undo())
        XCTAssertEqual(store.notes.all.count, ProcessNoteStore.most)
        XCTAssertTrue(r.model.removed.isEmpty)
    }

    func testAStoreThatCannotBeWrittenLosesNothing() throws {
        let folder = tempDir(), file = folder.appendingPathComponent("notes.json"), store = ProcessNoteStore(file: file)
        put(store, note("/opt/a", nil, "one"), note("/opt/b", nil, "two", .red))
        func turn(_ mode: Int) throws { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: folder.path) }
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        let r = Rig(store)
        try turn(0o500)
        r.model.remove(r.list.visible)
        XCTAssertEqual(r.names, ["a", "b"])
        XCTAssertEqual(r.model.said?.hasPrefix("Not saved: "), true)
        XCTAssertTrue(r.model.undoLine == nil, "nothing went, so nothing can come back")
        r.model.highlight(.green, [try r.row("b")])
        XCTAssertEqual(try r.row("b").cells[1].text, "Red")
        try turn(0o700)
        r.model.remove([try r.row("a")])
        XCTAssertTrue(r.model.said == nil)
        try turn(0o500)
        XCTAssertTrue(r.model.undo())
        XCTAssertEqual(r.model.said?.hasPrefix("Not saved: "), true)
        XCTAssertEqual(r.model.undoLine, "1 entry removed.", "it is kept for another try")
        try turn(0o700)
        r.model.undo()
        XCTAssertEqual(r.names, ["a", "b"])
    }

    func testTheHighlightAndCollapsedAndWhatGoesWithThem() throws {
        let r = Rig(three())
        func highlight(_ title: String) throws {
            let rows = r.list.visible.filter { r.list.selection.contains($0.id) }
            let menu = try XCTUnwrap(r.list.items?(rows).first { $0.title == "Highlight" }?.submenu)
            XCTAssertEqual(menu.items.map(\.title), ["None", "Red", "Orange", "Yellow", "Green", "Blue", "Purple"])
            (try XCTUnwrap(menu.items.first { $0.title == title }) as? ProcessMenuItem)?.press()
        }
        r.choose("a", "b", "c")
        try highlight("Purple")
        XCTAssertEqual(Set(r.store.notes.all.map(\.highlight)), ["purple"])
        XCTAssertEqual(r.list.selection.count, 3)
        r.model.toggleCollapsed(r.list.visible)
        XCTAssertTrue(r.store.notes.all.allSatisfy(\.isCollapsed), "on for all when one lacks it")
        r.model.toggleCollapsed(r.list.visible)
        XCTAssertFalse(r.store.notes.all.contains(where: \.isCollapsed))
        XCTAssertTrue(r.model.undoLine == nil)
        r.choose("a", "b", "c")
        try highlight("None")
        XCTAssertEqual(r.names, ["a", "c"], "b had nothing else")
        XCTAssertEqual(r.model.undoLine, "1 entry removed.")
        r.model.undo()
        XCTAssertEqual(r.store.notes.note(.init(path: "/opt/b")), note("/opt/b", nil, "", .purple))
    }

    // MARK: the programs

    func testGoToProgramWithNoneOneAndThreeRunning() async throws {
        let store = three()
        put(store, note("/opt/tool", secret, "exact"), note("/opt/tool", nil, "any"))
        let r = Rig(store, arguments: { $0.pid == 21 ? secret : ["tool"] })
        XCTAssertEqual(try r.hint("a"), "Go to Program is not possible: it is still being read which programs run")
        // The highest number is the oldest: numbers start again from below.
        r.model.take([fakeProcess(5, start: 30, path: "/opt/a"), fakeProcess(6, start: 20, path: "/opt/a"), fakeProcess(900, start: 10, path: "/opt/a"),
                      fakeProcess(7, path: "/opt/b"), fakeProcess(20, path: "/opt/tool"), fakeProcess(21, path: "/opt/tool"), fakeProcess(8)])
        XCTAssertEqual(r.model.status, "5 entries, 2 running")
        await eventually("the arguments") { r.model.status == "5 entries, 4 running" }
        XCTAssertFalse(try r.row("c").canOpen)
        XCTAssertEqual(try r.hint("c"), "Go to Program is not possible: the program does not run now")
        r.model.go(try r.row("c"))
        XCTAssertTrue(r.went.isEmpty)
        r.model.go(try r.row("b"))
        XCTAssertTrue(r.model.said == nil)
        r.model.go(try r.row("a"))
        XCTAssertEqual(r.model.said, "a, 1 of 3, the oldest")
        let tools = r.list.visible.filter { $0.cells.first?.text == "tool" }
        for tool in tools { r.model.go(tool) }
        XCTAssertEqual(r.went.prefix(2), [7, 900])
        XCTAssertEqual(Set(r.went.dropFirst(2)), [20, 21], "each entry has its own program")

        r.why = "the search in the tab Processes hides its program"
        r.model.go(try r.row("a"))
        XCTAssertEqual(r.model.said, "Go to Program: the search in the tab Processes hides its program")
        r.tell?("Go to Program: too late")
        XCTAssertEqual(r.model.said, "Go to Program: too late")

        r.model.take([fakeProcess(21, path: "/opt/tool")])
        let any = try XCTUnwrap(r.list.visible.first { $0.cells.first?.text == "tool" && $0.cells[5].text == "Any" })
        XCTAssertEqual(r.list.openingHint?([any])?.hasSuffix("each one that runs has an entry of its own, for its arguments"), true)
        XCTAssertFalse(any.canOpen)
        r.model.take([fakeProcess(20, path: "/opt/tool")])
        let exact = try XCTUnwrap(r.list.visible.first { $0.cells[5].text == "Only these" })
        await eventually("asked again") { r.list.openingHint?([exact])?.contains("but not with these arguments") == true }
    }

    /// The window's own reading is slow, and the main window's comes meanwhile.
    func testAnOlderReadingDoesNotReplaceANewerOne() async throws {
        let feed = OwnReading([fakeProcess(1, path: "/opt/a")])
        feed.held = true
        let r = Rig(three(), read: { await feed.read() })
        r.model.readPrograms()
        r.model.readPrograms()
        await eventually("it reads") { feed.reads == 1 }
        r.model.take([fakeProcess(2, path: "/opt/b")])
        feed.held = false
        await eventually("done") { feed.running == 0 }
        for _ in 0..<5 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(try r.row("b").canOpen && !r.row("a").canOpen)
        r.model.readPrograms()
        await eventually("the next one counts") { (try? r.row("a").canOpen) == true }
        XCTAssertEqual(feed.reads, 2, "one at a time")
    }

    func testShowInFinder() async throws {
        let folder = tempDir(), there = folder.appendingPathComponent("tool").path, store = ProcessNoteStore(file: nil)
        XCTAssertTrue(FileManager.default.createFile(atPath: there, contents: nil))
        put(store, note(there, nil, "x"), note("/opt/gone/api", nil, "x"))
        let r = Rig(store)
        r.model.showInFinder(try r.row("tool"))
        await eventually("shown") { r.revealed == [there] }
        r.model.showInFinder(try r.row("api"))
        await eventually("said") { r.model.said == "The file of api is no longer there" }
        XCTAssertEqual(r.revealed.count, 1)
        XCTAssertEqual(r.list.items?(r.list.visible).first?.isEnabled, false, "one at a time")
    }

    /// Printed: 1,000 entries with the longest comments.
    func testTheCostOfAThousandEntries() throws {
        let store = ProcessNoteStore(file: nil), text = String(repeating: "Answers the shop. ", count: 111)
        XCTAssertNil(store.change { $0.set((0..<1_000).map { note("/opt/tools/api \($0)", nil, text, ProcessHighlight.allCases[$0 % 6]) }); return nil })
        func timed(_ run: () -> Void) -> Double {
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            run()
            return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6
        }
        var rig: Rig?
        let shown = timed { rig = Rig(store) }, r = try XCTUnwrap(rig)
        let found = timed { r.list.filter = "api 77 shop" }
        XCTAssertEqual(r.list.visible.count, 19, "77 to 977 and 770 to 779")
        r.list.filter = ""
        let read = timed { r.model.take((0..<700).map { fakeProcess($0, path: "/opt/tools/api \($0)") }) }, again = timed { r.model.take((0..<700).map { fakeProcess($0, path: "/opt/tools/api \($0)") }) }
        let one = timed { r.model.highlight(nil, Array(r.list.visible.prefix(1))) }
        let removed = timed { r.model.remove(r.list.visible) }, back = timed { r.model.undo() }
        print("NOTES 1000: shown in \(shown) ms, searched in \(found) ms, 700 programs matched in \(read) ms and with nothing new in \(again) ms, one changed in \(one) ms, all removed in \(removed) ms and back in \(back) ms (debug build)")
        XCTAssertEqual(r.list.visible.count, 1_000)
        for (what, time) in [("shown", shown), ("searched", found), ("read", read), ("removed", removed), ("back", back)] { XCTAssertLessThan(time, 1_500, what) }
        XCTAssertLessThan(again, 100, "each reading of the main window")
        XCTAssertLessThan(one, shown * 0.7, "the other rows are not made again")
    }
}

/// #3169: the window itself. It is built and never shown.
@MainActor
final class ProcessNoteWindowTests: XCTestCase {
    @MainActor private final class Rig {
        let main = ProcessInspectorWindow(), store: ProcessNoteStore, feed: ProcessFeed, own: OwnReading
        var presented = 0, onTop = false, revealed: [String] = []
        var notes: ProcessNoteWindow { main.notes }
        init(_ store: ProcessNoteStore, _ rows: [ProcessRow] = []) {
            (self.store, feed, own) = (store, ProcessFeed(rows), OwnReading(rows))
            main.present = { _ in }
            main.rememberFrame = { _ in }
            main.isCovered = { _ in false }
            // Each one is still the program that it was.
            let signals = ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in XCTFail("a signal"); return "a test" }, start: { pid in rows.first { $0.id.pid == pid }?.id.startedMicroseconds })
            main.makeModel = { [unowned self] in feed.model(signals: signals) }
            notes.present = { [unowned self] _ in presented += 1 }
            notes.rememberFrame = { _ in }
            notes.isOnTop = { [unowned self] in onTop }
            notes.makeModel = { [unowned self] in
                let own = own
                return ProcessNoteList(store: self.store, read: { await own.read() })
            }
            main.extLive = true
        }
    }
    private func rig(_ store: ProcessNoteStore = ProcessNoteStore(file: nil), _ rows: [ProcessRow] = []) -> Rig {
        let r = Rig(store, rows)
        addTeardownBlock { @MainActor in r.main.extLive = false }
        return r
    }
    private func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }
    private func settle(_ window: NSWindow?) async {
        for _ in 0..<6 { window?.contentView?.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
    }
    private func key(_ text: String, _ code: UInt16, _ held: NSEvent.ModifierFlags = [], again: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: held, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: again, keyCode: code))
    }
    private func opened(_ r: Rig) async throws -> (ProcessNoteList, ProcessNoteNSWindow, PlainListTable, PlainListController) {
        XCTAssertTrue(r.notes.open())
        let window = try XCTUnwrap(r.notes.window)
        await settle(window)
        let table = try XCTUnwrap(views(PlainListTable.self, in: window.contentView).first)
        return (try XCTUnwrap(r.notes.model), window, table, try XCTUnwrap(table.delegate as? PlainListController))
    }
    private func three() -> ProcessNoteStore {
        let store = ProcessNoteStore(file: nil)
        put(store, note("/opt/a", nil, "first", .red), note("/opt/b", nil, "second"), note("/opt/c", nil, "third", .blue))
        return store
    }

    func testOneWindowThatStaysWithoutTheMainOneAndGoesWithTheExtension() throws {
        let r = rig()
        XCTAssertTrue(r.main.show())
        ProcessCommand.notes.run(in: try XCTUnwrap(r.main.model))
        let window = try XCTUnwrap(r.notes.window)
        XCTAssertEqual(window.title, "Comments and Highlights")
        XCTAssertTrue(r.notes.open() && r.notes.window === window)
        XCTAssertEqual(r.presented, 2)
        r.main.window?.close()
        XCTAssertTrue(r.main.window == nil && r.notes.window === window)
        AppDelegate.applyThemedWindowSizing([window], scale: 1.5)
        XCTAssertEqual(window.contentMinSize, NSSize(width: 780, height: 450))
        r.main.extLive = false
        XCTAssertTrue(r.notes.window == nil && r.notes.model == nil)
        XCTAssertFalse(r.notes.open())
        r.main.extLive = true
        XCTAssertTrue(r.notes.open())
        XCTAssertFalse(window.isVisible)
    }

    func testTheMarksTheMenuAndTheKeys() async throws {
        let r = rig(three(), [fakeProcess(4, path: "/opt/a")]), (model, window, table, controller) = try await opened(r)
        await eventually("its own reading") { model.status == "3 entries, 1 running" }
        await settle(window)
        XCTAssertEqual(table.tableColumns.map(\.title), ["Program \u{2191}", "Highlight", "Comment", "Collapsed", "Background", "Arguments", "Path"])
        XCTAssertEqual(table.rowHeight, sz(18))
        func cell(_ row: Int, _ column: Int) -> PlainListCellView? { table.view(atColumn: column, row: row, makeIfNecessary: true) as? PlainListCellView }
        let red = cell(0, 1)?.icon?.image, none = cell(1, 1)?.icon?.image, blue = cell(2, 1)?.icon?.image
        XCTAssertTrue(red != nil && red !== blue && red?.size.width == sz(12))
        XCTAssertEqual(none?.size, .zero, "no mark")
        XCTAssertTrue(cell(0, 0)?.icon?.image === ProcessIcons.general && cell(0, 2)?.icon == nil)
        model.highlight(nil, [model.list.visible[0]])
        await settle(window)
        XCTAssertEqual(cell(0, 1)?.icon?.image?.size, .zero, "a cell that is used again loses its mark")

        let menu = controller.menu(row: 0, column: 0)
        XCTAssertEqual(menu.items.map(\.title), ["Go to Program", "Copy Path", "Show in Finder", "", "Always in Background", "Highlight", "Collapse by Default", "", "Remove", "", "Copy", "Copy \"Program\"", "Copy All", "", "Sort By", "Columns", "", "Save\u{2026}"])
        XCTAssertEqual(menu.items.first?.isEnabled, true)
        let other = controller.menu(row: 1, column: 0)
        XCTAssertEqual(other.items.first?.isEnabled, false)
        XCTAssertEqual(other.items.first?.toolTip, "Go to Program is not possible: the program does not run now")

        XCTAssertTrue(window.firstResponder === table, "the list has the keys from the start")
        table.selectRowIndexes([0, 1], byExtendingSelection: false)
        table.keyDown(with: try key("\u{7F}", 51, again: true))
        XCTAssertEqual(model.list.visible.count, 3, "a key that is held removes nothing")
        table.keyDown(with: try key("\u{7F}", 51))
        XCTAssertEqual(model.list.visible.count, 1)
        await settle(window)
        // In the filter Command-Z is for what was typed.
        model.list.focusField?()
        XCTAssertTrue(window.firstResponder is NSText)
        _ = window.performKeyEquivalent(with: try key("z", 6, .command))
        XCTAssertEqual(model.list.visible.count, 1)
        XCTAssertTrue(window.makeFirstResponder(table))
        XCTAssertTrue(window.performKeyEquivalent(with: try key("z", 6, .command)))
        XCTAssertEqual(model.list.visible.count, 3)
        model.list.filter = "first"
        window.sendEvent(try key("\u{1B}", 53))
        XCTAssertTrue(model.list.filter.isEmpty && r.notes.window != nil, "Escape empties the filter first")
        window.sendEvent(try key("\u{1B}", 53))
        XCTAssertTrue(r.notes.window == nil)
    }

    /// Copy takes the columns that are shown, so no argument.
    func testCopyHasNoArguments() async throws {
        defer { Pasteboard.general.clearContents() }
        let store = ProcessNoteStore(file: nil)
        put(store, note("/opt/tool", secret, "one\ntwo", .green))
        let (_, _, table, _) = try await opened(rig(store))
        table.selectRowIndexes([0], byExtendingSelection: false)
        table.onCopy?()
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "tool\tGreen\tone two\t\t\tOnly these\t/opt/tool")
    }

    func testReturnGoesToTheProgramInTheMainWindowAlsoWhenThatIsClosed() async throws {
        let rows = [fakeProcess(4, path: "/opt/a"), fakeProcess(5, path: "/opt/b")], r = rig(three(), rows), (model, _, table, _) = try await opened(r)
        await eventually("its own reading") { model.status == "3 entries, 2 running" }
        await settle(r.notes.window)
        table.selectRowIndexes([1], byExtendingSelection: false)
        table.keyDown(with: try key("\r", 36))
        XCTAssertTrue(r.main.window != nil, "it opens")
        await eventually("chosen") { r.main.model?.actions.selected == [rows[1].id] }
        XCTAssertTrue(model.said == nil)
        r.main.model?.stop()
    }

    func testTheScrollPlaceStaysWhenAnEntryChanges() async throws {
        let store = ProcessNoteStore(file: nil)
        XCTAssertNil(store.change { $0.set((100..<300).map { note("/opt/\($0)", nil, "x") }); return nil })
        let (model, window, table, _) = try await opened(rig(store)), clip = try XCTUnwrap(table.enclosingScrollView?.contentView)
        table.scrollRowToVisible(150)
        let place = clip.bounds.minY, id = model.list.visible[145].id
        XCTAssertGreaterThan(place, 0)
        table.selectRowIndexes([145], byExtendingSelection: false)
        put(store, note("/opt/245", nil, "changed", .red))
        await settle(window)
        XCTAssertEqual(clip.bounds.minY, place, accuracy: 0.5)
        XCTAssertEqual(model.list.selection, [id])
        XCTAssertEqual(table.selectedRowIndexes, [145])
    }

    func testADamagedFileAndItsLine() async throws {
        let folder = tempDir(), file = folder.appendingPathComponent("notes.json")
        try Data("{".utf8).write(to: file)
        let store = ProcessNoteStore(file: file), r = rig(store), (model, window, _, _) = try await opened(r)
        XCTAssertEqual(store.problem, "The file with your comments and highlights is damaged. It is kept as notes-damaged.json, and the list starts empty.")
        XCTAssertTrue(model.status.isEmpty)
        func height(_ store: ProcessNoteStore) -> CGFloat {
            let host = NSHostingView(rootView: ProcessNoteListView(model: ProcessNoteList(store: store)).environment(\._accessibilityReduceMotion, true))
            host.frame = NSRect(x: 0, y: 0, width: 520, height: 460)
            host.layoutSubtreeIfNeeded()
            return views(PlainListTable.self, in: host).first?.enclosingScrollView?.frame.height ?? 0
        }
        XCTAssertLessThan(height(store), height(ProcessNoteStore(file: nil)) - 10, "the line has its place under the list")
        XCTAssertFalse(window.isVisible)
    }

    /// At the usual size every column is there, with permanent bars too; at the smallest one the list scrolls sideways.
    func testTheColumnsFit() async throws {
        _ = ThemeStore.shared
        let (_, window, table, _) = try await opened(rig(three())), clip = try XCTUnwrap(table.enclosingScrollView)
        let bar = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        XCTAssertLessThanOrEqual(ProcessNoteList.columns.reduce(0) { $0 + sz($1.width) } + bar, sz(860))
        window.setContentSize(ProcessNoteWindow.contentMinSize(scale: ThemeRuntime.scale))
        await settle(window)
        XCTAssertGreaterThan(table.frame.width, clip.contentView.bounds.width)
        // #3171: beside the panel, with a permanent bar below.
        XCTAssertGreaterThanOrEqual(clip.frame.height - (table.headerView?.frame.height ?? 0) - bar, 3 * table.rowHeight)
        for (place, column) in table.tableColumns.enumerated() where place != 2 && place != 6 {
            let needs = column.headerCell.cellSize.width.rounded(.up) + 1
            XCTAssertLessThanOrEqual(needs, column.width, column.title)
        }
        let text = PlainListLook(generation: 0, isMain: true).digits
        for (word, column) in [("Orange", 1), ("Yellow", 1), ("Purple", 1), ("Always", 4), ("Only these", 5)] {
            let width = (word as NSString).size(withAttributes: [.font: text]).width.rounded(.up) + 1 + (column == 1 ? sz(16) + sz(6) : 0) + 2 * sz(6)
            XCTAssertLessThanOrEqual(width, table.tableColumns[column].width, word)
        }
    }

    /// For the eye.
    func testLooks() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        func picture(_ name: String, isDark: Bool, isEmpty: Bool = false, isSmall: Bool = false) async throws {
            NSApplication.shared.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let store = ProcessNoteStore(file: nil)
            let words = ["Answers the shop. Restart it after midnight only, and ask the night shift before you do.", "", "Backup, may use the disk", "Belongs to the old printer", "", "Build server"]
            if !isEmpty {
                for (n, color) in ProcessHighlight.allCases.enumerated() { put(store, note("/opt/tools/bin/api-\(color.rawValue)", n == 2 ? secret : nil, words[n], color, collapsed: n % 3 == 0, always: n % 2 == 0)) }
                put(store, note("/Users/example/Projects/a folder with a long name/build/release/worker", nil, "No colour, only a comment"))
            }
            let r = rig(store, [fakeProcess(3, path: "/opt/tools/bin/api-red"), fakeProcess(4, path: "/opt/tools/bin/api-blue")])
            let (model, window, table, _) = try await opened(r)
            window.contentView?.appearance = NSApp?.appearance
            if isSmall { window.setContentSize(ProcessNoteWindow.contentMinSize(scale: ThemeRuntime.scale)) }
            if !isEmpty {
                model.remove([try XCTUnwrap(model.list.visible.first)])
                if !isSmall { model.undo() }
                table.selectRowIndexes([2], byExtendingSelection: false)
            }
            await settle(window)
            let page = try XCTUnwrap(window.contentView), picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(page.bounds.width) * 2, pixelsHigh: Int(page.bounds.height) * 2,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            picture.size = page.bounds.size
            page.cacheDisplay(in: page.bounds, to: picture)
            try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
            r.main.extLive = false
        }
        try await picture("look-dark-notes", isDark: true)
        try await picture("look-light-notes", isDark: false)
        try await picture("look-dark-notes-small", isDark: true, isSmall: true)
        try await picture("look-light-notes-small", isDark: false, isSmall: true)
        try await picture("look-light-notes-empty", isDark: false, isEmpty: true)
    }
}
