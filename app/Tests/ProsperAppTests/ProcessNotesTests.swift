import AppKit
import StatsCore
import SwiftUI
import XCTest
@testable import ProsperApp

@MainActor private func note(_ path: String, _ arguments: [String]? = nil, _ comment: String = "", _ color: ProcessHighlight? = nil, collapsed: Bool = false) -> ProcessNote {
    var note = ProcessNote(.init(path: path, arguments: arguments))
    (note.comment, note.highlight, note.isCollapsed) = (comment, color?.rawValue, collapsed)
    return note
}
@MainActor private func put(_ store: ProcessNoteStore, _ notes: ProcessNote..., file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(store.change { all in notes.forEach { all.set($0) }; return nil }, nil, file: file, line: line)
}

/// #3095: the file, and which program an entry is for. Every folder is a test's own.
@MainActor
final class ProcessNotesTests: XCTestCase {
    private func names(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    func testAnEntryIsForItsPathAndItsArgumentsOnly() {
        var notes = ProcessNotes()
        notes.set(note("/opt/tool", nil, "any"))
        XCTAssertEqual(notes.match("/opt/tool", ["tool", "-x"])?.comment, "any")
        XCTAssertFalse(notes.needsArguments("/opt/tool"), "nobody asks for the arguments")
        notes.set(note("/opt/tool", ["tool", "-a"], "exact"))
        XCTAssertTrue(notes.needsArguments("/opt/tool"))
        XCTAssertFalse(notes.needsArguments("/opt/other"))
        XCTAssertEqual(notes.match("/opt/tool", ["tool", "-a"])?.comment, "exact")
        for other in [["tool"], ["tool", "-a", ""], ["tool", "-A"], ["-a", "tool"], []] { XCTAssertEqual(notes.match("/opt/tool", other)?.comment, "any", "\(other)") }
        XCTAssertEqual(notes.match("/opt/tool", nil)?.comment, "any", "not told")
        for other in ["/opt/tool2", "/opt/Tool", "/usr/opt/tool", "tool", "/opt/tool/"] { XCTAssertTrue(notes.match(other, ["tool", "-a"]) == nil, other) }
        // The same letters written in another way are another file.
        notes.set(note("/opt/caf\u{E9}", nil, "one sign"))
        XCTAssertTrue(notes.match("/opt/cafe\u{301}", nil) == nil)
        notes.set(note("/opt/cafe\u{301}", nil, "two signs"))
        XCTAssertEqual(notes.match("/opt/caf\u{E9}", nil)?.comment, "one sign")
        XCTAssertEqual(notes.match("/opt/cafe\u{301}", nil)?.comment, "two signs")
    }

    func testTheFileKeepsEverythingAndWhatANewerVersionWrote() throws {
        let folder = tempDir(), file = folder.appendingPathComponent("deep/notes.json")
        let store = ProcessNoteStore(file: file)
        XCTAssertTrue(store.problem == nil && store.notes.all.isEmpty, "no file yet")
        put(store, note("/opt/a", nil, "one\ntwo \"three\" \u{1F980}", .blue, collapsed: true), note("/opt/a", ["a", ""], "", .red))
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual(names(file.deletingLastPathComponent()), ["notes.json"], "nothing is left beside it")
        XCTAssertEqual(ProcessNoteStore(file: file).notes, store.notes)

        let newer = #"{"version": 7, "shapes": [1, {"a": null}], "notes": [{"path": "/opt/b", "highlight": "ultraviolet", "icon": {"n": 5}}, {"path": "/opt/c", "icon": 1}]}"#
        try Data(newer.utf8).write(to: file)
        let second = ProcessNoteStore(file: file)
        XCTAssertTrue(second.problem == nil)
        XCTAssertTrue(second.notes.match("/opt/b", nil)?.kind == nil, "a colour that is not known gives none")
        XCTAssertEqual(second.notes.all.count, 2)
        var changed = try XCTUnwrap(second.notes.match("/opt/b", nil))
        changed.comment = "mine"
        put(second, changed)
        let read = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? NSDictionary)
        let wanted: NSDictionary = ["version": 7, "shapes": [1, ["a": NSNull()]] as [Any], "notes": [
            ["path": "/opt/b", "highlight": "ultraviolet", "icon": ["n": 5], "comment": "mine"] as [String: Any], ["path": "/opt/c", "icon": 1] as [String: Any]]]
        XCTAssertEqual(read, wanted)
    }

    func testADamagedForeignOrTooLargeFileIsPutAsideOnceAndNeverWrittenOver() throws {
        let bad: [(String, Data)] = [
            ("damaged", Data(#"{"version": 1, "notes": [{"path": "/op"#.utf8)), ("foreign", Data(#"{"items": []}"#.utf8)), ("empty", Data()),
            ("another shape", Data(#"{"notes": [{"path": "/opt/a", "comment": 5}]}"#.utf8)), ("no path", Data(#"{"notes": [{"comment": "a"}]}"#.utf8)),
            ("too large", Data(count: ProcessNoteStore.mostBytes + 1)),
        ]
        for (name, bytes) in bad {
            let folder = tempDir(), file = folder.appendingPathComponent("notes.json"), older = folder.appendingPathComponent("notes-damaged.json")
            try bytes.write(to: file)
            try Data("older".utf8).write(to: older)
            let store = ProcessNoteStore(file: file)
            XCTAssertTrue(store.notes.all.isEmpty, name)
            XCTAssertEqual(store.problem?.contains("notes-damaged-2.json"), true, name)
            XCTAssertEqual(names(folder), ["notes-damaged-2.json", "notes-damaged.json"], name)
            XCTAssertEqual(try Data(contentsOf: older), Data("older".utf8), name)
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("notes-damaged-2.json")), bytes, name)
            put(store, note("/opt/a", nil, "new"))
            let second = ProcessNoteStore(file: file)
            XCTAssertTrue(second.problem == nil, "\(name): said once")
            XCTAssertEqual(second.notes.match("/opt/a", nil)?.comment, "new", name)
        }
    }

    func testWhatCannotBeReadOrWrittenSaysSoAndNothingChanges() throws {
        let folder = tempDir(), file = folder.appendingPathComponent("notes.json"), store = ProcessNoteStore(file: file)
        put(store, note("/opt/a", nil, "old"))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        let why = store.change { $0.set(note("/opt/a", nil, "new")); return nil }
        XCTAssertEqual(why, "Not saved: Permission denied.")
        XCTAssertEqual(store.notes.match("/opt/a", nil)?.comment, "old")
        // Damaged, and it cannot be put aside either.
        try Data("no".utf8).write(to: file)
        let blocked = ProcessNoteStore(file: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        XCTAssertTrue(blocked.problem != nil)
        XCTAssertEqual(blocked.change { $0.set(note("/opt/a", nil, "new")); return nil }, blocked.problem)
        XCTAssertEqual(try Data(contentsOf: file), Data("no".utf8), "not written over")
        // Not readable, and a folder in its place.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        XCTAssertTrue(ProcessNoteStore(file: file).change { $0.set(note("/opt/a", nil, "new")); return nil } != nil)
        XCTAssertTrue(ProcessNoteStore(file: folder).problem != nil)
        XCTAssertEqual(names(folder), ["notes.json"])
    }

    func testTheLimitAndTheEntryThatGoesAway() {
        let store = ProcessNoteStore(file: nil)
        XCTAssertEqual(store.change { all in for n in 0..<ProcessNoteStore.most { all.set(note("/opt/\(n)", nil, "c")) }; return nil }, nil)
        XCTAssertEqual(store.change { $0.set(note("/opt/more", nil, "c")); return nil }, "1,000 programs have a comment, a highlight or a rule already. Take one away first.")
        XCTAssertEqual(store.notes.all.count, 1_000)
        put(store, note("/opt/5", nil, "changed"))
        XCTAssertEqual(store.notes.match("/opt/5", nil)?.comment, "changed")
        var count = 0
        let watch = store.changes.sink { count += 1 }
        put(store, note("/opt/5"))
        XCTAssertTrue(store.notes.match("/opt/5", nil) == nil && store.notes.all.count == 999, "it says nothing any more")
        XCTAssertEqual(store.notes.match("/opt/999", nil)?.comment, "c", "the others are still found")
        put(store, note("/opt/never"))
        XCTAssertEqual(count, 1, "nothing changed the second time")
        watch.cancel()
        XCTAssertTrue(ProcessNoteStore.live.problem == nil && ProcessNoteStore.live.notes.all.isEmpty, "a test never has the person's own")
    }

    /// 1,000 rows and 1,000 entries, for every reading. Printed; the bound is wide for a build without optimisation on a busy Mac.
    func testTheTimeForEachReading() {
        var look = ProcessNoteLook(), all = ProcessNotes()
        let store = ProcessNoteStore(file: nil)
        store.change { notes in for n in 0..<1_000 { notes.set(note("/Applications/Example \(n).app/Contents/MacOS/Example", nil, "c \(n)")) }; return nil }
        all = store.notes
        look.notes = all
        let rows = (0..<1_000).map { fakeProcess(Int32($0 + 1), name: "Example", path: "/Applications/Example \($0 * 2).app/Contents/MacOS/Example") }
        var least = UInt64.max, found = 0
        for _ in 0..<20 {
            var some = rows
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            found = look.fill(&some).count
            least = min(least, clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start)
        }
        XCTAssertEqual(found, 500)
        print("PROCESS NOTES 1000 rows x 1000 entries \(Double(least) / 1e6) ms")
        XCTAssertLessThan(least, 10_000_000)
    }
}

/// #3095: in the list of the processes.
@MainActor
final class ProcessNotesListTests: XCTestCase {
    private let launcher = fakeProcess(1, name: "launcher", path: "/opt/launcher"), tool = fakeProcess(7, parent: 1, name: "tool", path: "/opt/tool")

    private func started(_ feed: ProcessFeed, _ model: ProcessInspectorModel) async {
        addTeardownBlock { @MainActor in feed.held = false; model.stop() }
        model.start()
        await eventually("first") { feed.waits.count == 1 }
    }
    private func again(_ feed: ProcessFeed, _ rows: [ProcessRow]) async {
        let before = feed.waits.count
        feed.rows = rows
        feed.go()
        await eventually("again") { feed.waits.count == before + 1 }
    }
    private func row(_ model: ProcessInspectorModel, _ id: ProcessIdentity) -> ProcessRow? { model.rows.first { $0.id == id }?.row }
    private func menu(_ model: ProcessInspectorModel, _ ids: [ProcessIdentity]) -> NSMenu { ProcessTableController.rowMenu(ids, model.actions) }
    private func item(_ title: String, _ menu: NSMenu?) -> NSMenuItem? { menu?.items.first { $0.title == title } }
    private func press(_ item: NSMenuItem?, file: StaticString = #filePath, line: UInt = #line) {
        guard let item = item as? ProcessMenuItem else { return XCTFail("no item", file: file, line: line) }
        item.press()
    }

    func testTheCommentStandsInItsRowTheTipAndTheSearch() async {
        let store = ProcessNoteStore(file: nil), feed = ProcessFeed([launcher, tool]), model = feed.model(notes: store)
        put(store, note("/opt/tool", nil, "Nightly B\u{E4}ckup\n<b>of</b>\u{202E}the shop"))
        await started(feed, model)
        XCTAssertTrue(row(model, launcher.id)?.comment == nil)
        XCTAssertEqual(ProcessColumn.comment.spec.text(row(model, tool.id) ?? launcher), "Nightly B\u{E4}ckup <b>of</b> the shop")
        XCTAssertFalse(ProcessColumn.usual.contains(.comment))
        let tip = ProcessNameTip.text(row(model, tool.id) ?? launcher, nil)
        XCTAssertTrue(tip.hasSuffix("\nComment:\nNightly B\u{E4}ckup\n<b>of</b> the shop"), tip)
        model.type("backup")
        await eventually("found by its comment") { model.rows.filter(\.fits).map(\.id) == [self.tool.id] }
        model.toggle(.fuzzy)
        model.type("nghtly")
        await eventually("also loosely") { model.rows.filter(\.fits).map(\.id) == [self.tool.id] }
        // A new comment is looked through too, without another reading.
        put(store, note("/opt/tool"), note("/opt/launcher", nil, "nightly"))
        await eventually("the other one") { model.rows.filter(\.fits).map(\.id) == [self.launcher.id] }
        XCTAssertEqual(feed.reads, 1)
    }

    func testArgumentsAreReadOnceAndOnlyWhereAnEntryHasThem() async {
        final class Asked: @unchecked Sendable {
            let lock = NSLock()
            var all: [Int32] = [], wasMain = false
            func add(_ pid: Int32) { lock.withLock { all.append(pid); wasMain = wasMain || Thread.isMainThread } }
            var pids: [Int32] { lock.withLock { all.sorted() } }
        }
        let asked = Asked(), store = ProcessNoteStore(file: nil)
        let second = fakeProcess(8, parent: 1, name: "tool", path: "/opt/tool"), third = fakeProcess(9, parent: 1, name: "tool", path: "/opt/tool")
        put(store, note("/opt/tool", nil, "any"))
        let feed = ProcessFeed([launcher, tool, second, third])
        let model = feed.model(notes: store, readArguments: { id in
            asked.add(id.pid)
            return id.pid == 9 ? .not(.refused) : .given(ProcessArguments(["tool", id.pid == 7 ? "-a" : "-b"]))
        })
        await started(feed, model)
        XCTAssertEqual(asked.pids, [], "no entry has arguments")
        XCTAssertEqual(row(model, tool.id)?.comment, "any")
        put(store, note("/opt/tool", ["tool", "-a"], "exact"))
        await eventually("told") { self.row(model, self.tool.id)?.comment == "exact" }
        XCTAssertEqual(row(model, second.id)?.comment, "any", "other arguments")
        XCTAssertEqual(row(model, third.id)?.comment, "any", "macOS does not tell")
        await again(feed, [launcher, tool, second, third])
        XCTAssertEqual(asked.pids, [7, 8, 9], "once each")
        XCTAssertFalse(asked.wasMain)
        XCTAssertEqual(row(model, tool.id)?.comment, "exact")
        // The pid is given again, to another program: nothing of the old one stays.
        let other = fakeProcess(7, parent: 1, start: 99_000, name: "tool", path: "/opt/other")
        await again(feed, [launcher, other, second, third])
        XCTAssertTrue(row(model, other.id) != nil && row(model, other.id)?.comment == nil)
        XCTAssertEqual(asked.pids, [7, 8, 9])
    }

    func testAnEntryWrittenDuringAReadingIsNotLost() async {
        let store = ProcessNoteStore(file: nil), feed = ProcessFeed([launcher, tool]), model = feed.model(notes: store)
        await started(feed, model)
        feed.held = true
        feed.go()
        await eventually("it reads") { feed.running == 1 }
        put(store, note("/opt/tool", nil, "now", .green))
        XCTAssertEqual(row(model, tool.id)?.comment, "now", "at once")
        feed.held = false
        await eventually("second") { feed.waits.count == 2 }
        XCTAssertEqual(row(model, tool.id)?.comment, "now")
        XCTAssertEqual(model.kind(of: tool.id), .highlightGreen)
        model.stop()
        put(store, note("/opt/tool"))
        XCTAssertTrue(model.kind(of: tool.id) == nil, "a closed window has none")
    }

    func testAHighlightGoesBeforeTheOtherColoursButNotBeforeNewAndEnded() async {
        let store = ProcessNoteStore(file: nil), feed = ProcessFeed([launcher, tool]), model = feed.model(coloursOff: [], notes: store)
        let new = fakeProcess(9, parent: 1, name: "new", path: "/opt/new")
        let usual = ProcessRowKind.first(ProcessRowTraits(tool), off: [])
        put(store, note("/opt/tool", nil, "", .red), note("/opt/new", nil, "", .blue))
        await started(feed, model)
        XCTAssertEqual(model.kind(of: tool.id), .highlightRed)
        XCTAssertNotEqual(model.kind(of: launcher.id), .highlightRed)
        await again(feed, [launcher, tool, new])
        XCTAssertEqual(model.kind(of: new.id), .new)
        await again(feed, [launcher, tool])
        XCTAssertEqual(model.kind(of: new.id), .ended)
        model.setColoursOff(Set(ProcessRowKind.allCases))
        XCTAssertEqual(model.kind(of: tool.id), .highlightRed, "the switches are of the other colours")
        model.setColoursOff([])
        put(store, note("/opt/tool"))
        XCTAssertEqual(model.kind(of: tool.id), usual)
        XCTAssertEqual(Set(ProcessRowKind.highlights.map(\.meaning)), ["Highlighted by you"])
        XCTAssertEqual(ProcessRowKind.highlightRed.word, "highlighted red")
        XCTAssertEqual(ProcessHighlight.allCases.map(\.title), ["Red", "Orange", "Yellow", "Green", "Blue", "Purple"])
    }

    func testTheRowMenuHighlightsSeveralAtOnce() async throws {
        let file = tempDir().appendingPathComponent("notes.json"), store = ProcessNoteStore(file: file)
        let nameless = fakeProcess(30, parent: 1, name: "hidden", path: nil), feed = ProcessFeed([launcher, tool, nameless]), model = feed.model(notes: store)
        await started(feed, model)
        let both = [launcher.id, tool.id, nameless.id]
        var colors = item("Highlight", menu(model, both))?.submenu
        XCTAssertEqual(colors?.items.map(\.title), ["None", "Red", "Orange", "Yellow", "Green", "Blue", "Purple"])
        XCTAssertEqual(colors?.items.map { $0.image != nil }, [false] + Array(repeating: true, count: 6))
        XCTAssertEqual(colors?.items.map(\.state), [.on, .off, .off, .off, .off, .off, .off])
        press(item("Orange", item("Highlight", menu(model, [tool.id]))?.submenu))
        XCTAssertEqual(feed.said.last, "Highlighted orange")
        colors = item("Highlight", menu(model, both))?.submenu
        XCTAssertEqual(colors?.items.map(\.state), [.mixed, .off, .mixed, .off, .off, .off, .off])
        press(item("Purple", colors))
        XCTAssertEqual([launcher, tool].map { model.kind(of: $0.id) }, [.highlightPurple, .highlightPurple])
        XCTAssertEqual(item("Purple", item("Highlight", menu(model, both))?.submenu)?.state, .on)
        XCTAssertEqual(ProcessNoteStore(file: file).notes.all.count, 2)

        let none = menu(model, [nameless.id])
        XCTAssertEqual(item("Highlight", none)?.isEnabled, false)
        XCTAssertEqual(item("Highlight", none)?.toolTip?.contains("macOS does not tell"), true)
        XCTAssertTrue(item("Highlight", ProcessTableController.rowMenu([tool.id], model.actions, inOwnWindow: true)) == nil)

        let folder = file.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        press(item("None", item("Highlight", menu(model, both))?.submenu))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        XCTAssertEqual(model.actions.notes.map(\.text), ["Not saved: Permission denied."])
        XCTAssertEqual(model.kind(of: tool.id), .highlightPurple)
        press(item("None", item("Highlight", menu(model, both))?.submenu))
        XCTAssertTrue(store.notes.all.isEmpty && model.kind(of: tool.id) == nil)
    }

    func testABranchIsClosedOnceWhenItsProgramAppears() async {
        let store = ProcessNoteStore(file: nil), parent = fakeProcess(20, parent: 1, name: "shell", path: "/opt/shell"), child = fakeProcess(21, parent: 20, name: "child", path: "/opt/child")
        let feed = ProcessFeed([launcher, parent, child]), model = feed.model(notes: store)
        await started(feed, model)
        XCTAssertEqual(item("Collapse by Default", menu(model, [child.id]))?.isEnabled, false, "it has no branch")
        press(item("Collapse by Default", menu(model, [parent.id, child.id])))
        XCTAssertEqual(store.notes.all.map(\.key.path), ["/opt/shell"])
        XCTAssertEqual(item("Collapse by Default", menu(model, [parent.id]))?.state, .on)
        await again(feed, [launcher, parent, child])
        XCTAssertTrue(row(model, child.id) != nil, "a tick closes nothing that is there already")

        let next = fakeProcess(40, parent: 1, name: "shell", path: "/opt/shell"), below = fakeProcess(41, parent: 40, name: "child", path: "/opt/child")
        await again(feed, [launcher, parent, child, next])
        await again(feed, [launcher, parent, child, next, below])
        XCTAssertTrue(row(model, next.id) != nil && row(model, below.id) == nil, "closed, also with a child that came later")
        model.setOpen(next.id, true)
        await again(feed, [launcher, parent, child, next, below])
        XCTAssertTrue(row(model, below.id) != nil, "what the person opens stays open")
        press(item("Collapse by Default", menu(model, [parent.id])))
        XCTAssertTrue(store.notes.all.isEmpty)
    }

    func testABranchThatIsOpenStaysOpenWhenAnEntryWithArgumentsComes() async {
        let store = ProcessNoteStore(file: nil), parent = fakeProcess(20, parent: 1, name: "shell", path: "/opt/shell"), child = fakeProcess(21, parent: 20, name: "child", path: "/opt/child")
        put(store, note("/opt/shell", nil, "", collapsed: true))
        let feed = ProcessFeed([launcher, parent, child])
        let model = feed.model(notes: store, readArguments: { _ in .given(ProcessArguments(["shell", "-l"])) })
        let id = parent.id
        await started(feed, model)
        XCTAssertTrue(row(model, child.id) == nil, "closed when it appeared")
        model.setOpen(parent.id, true)
        XCTAssertTrue(row(model, child.id) != nil)
        put(store, note("/opt/shell", ["shell", "-l"], "mine", collapsed: true))
        await eventually("its arguments are known") { self.row(model, id)?.comment == "mine" }
        XCTAssertTrue(row(model, child.id) != nil, "the person had opened it")
    }

    func testAProblemWithTheFileIsSaidInTheWindow() async throws {
        let file = tempDir().appendingPathComponent("notes.json")
        try Data("no".utf8).write(to: file)
        let store = ProcessNoteStore(file: file), feed = ProcessFeed([launcher]), model = feed.model(notes: store)
        await started(feed, model)
        XCTAssertEqual(model.actions.notes.map(\.text), [store.problem])
    }
}

/// #3095: the comment in a program's own window.
@MainActor
final class ProcessNoteEditorTests: XCTestCase {
    private let tool = fakeProcess(7, parent: 1, name: "tool", path: "/opt/tool")
    private let secret = ["tool", "--password", "hunter2"]

    private func editor(_ store: ProcessNoteStore, _ path: String? = "/opt/tool", center: NotificationCenter = NotificationCenter(),
                        answer: ProcessDetailAnswer<ProcessArguments>? = nil) -> ProcessNoteEditor {
        let answer = answer ?? .given(ProcessArguments(secret))
        return ProcessNoteEditor(store: store, path: path, quitting: center) { answer }
    }

    func testSavingRevertAndWhatOthersWrite() {
        let center = NotificationCenter(), store = ProcessNoteStore(file: nil), e = editor(store, center: center)
        XCTAssertFalse(e.isDirty)
        e.type("one\ntwo")
        XCTAssertTrue(e.isDirty && store.notes.all.isEmpty)
        XCTAssertTrue(e.save())
        XCTAssertEqual(store.notes.all, [note("/opt/tool", nil, "one\ntwo")])
        XCTAssertFalse(e.isDirty)
        e.type("three")
        e.revert()
        XCTAssertEqual(e.text, "one\ntwo")
        XCTAssertFalse(e.isDirty)
        put(store, note("/opt/tool", nil, "elsewhere", .red))
        XCTAssertEqual(e.text, "elsewhere")
        e.type("mine")
        put(store, note("/opt/tool", nil, "elsewhere", .blue))
        XCTAssertEqual(e.text, "mine", "a text that is not saved stays")
        center.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertEqual(store.notes.all, [note("/opt/tool", nil, "mine", .blue)], "Prosper quits; the colour is the last one")
        e.type(" \n ")
        XCTAssertTrue(e.save())
        XCTAssertEqual(e.text, "")
        XCTAssertEqual(store.notes.all, [note("/opt/tool", nil, "", .blue)])
        e.type("last")
        e.stop()
        XCTAssertEqual(store.notes.match("/opt/tool", nil)?.comment, "last")
        e.type("after")
        XCTAssertEqual(e.text, "")
    }

    func testATextThatIsTooLongStaysInTheField() {
        let store = ProcessNoteStore(file: nil), e = editor(store), long = String(repeating: "x", count: 2_001)
        e.type(long)
        XCTAssertFalse(e.save())
        XCTAssertEqual(e.message, "Not saved: a comment has at most 2,000 characters, and this one has 2,001.")
        XCTAssertEqual(e.text, long)
        XCTAssertTrue(store.notes.all.isEmpty)
        e.type(String(long.dropLast()))
        XCTAssertTrue(e.message == nil && e.save())
        e.type("x" + String(repeating: "\u{301}", count: 20_000))
        XCTAssertFalse(e.save(), "one character of 40 KB")
    }

    func testOnlyWithTheseArguments() async {
        let store = ProcessNoteStore(file: nil), e = editor(store)
        put(store, note("/opt/tool", nil, "mine", .red))
        e.tick(true)
        await eventually("read") { e.isOnly }
        XCTAssertEqual(store.notes.all.count, 1, "nothing is kept before it is saved")
        XCTAssertTrue(e.isDirty && e.save())
        XCTAssertEqual(store.notes.all, [note("/opt/tool", nil, "", .red), note("/opt/tool", secret, "mine", .red)])
        // Another window of the same file, with these arguments and with others.
        let same = editor(store), other = editor(store, answer: .given(ProcessArguments(["tool"])))
        await eventually("both know") { same.text == "mine" && !other.isAsking }
        XCTAssertTrue(same.isOnly && other.text.isEmpty && !other.isOnly)
        other.type("others")
        XCTAssertTrue(other.save())
        e.tick(false)
        XCTAssertFalse(e.save(), "the others have one")
        XCTAssertEqual(e.message, ProcessNoteEditor.taken)
        XCTAssertEqual(store.notes.match("/opt/tool", secret)?.comment, "mine")
        other.type("")
        XCTAssertTrue(other.save())
        XCTAssertTrue(e.save())
        XCTAssertEqual(store.notes.all, [note("/opt/tool", nil, "mine", .red)], "the arguments are not kept any more")

        for (answer, why) in [(ProcessDetailAnswer.not(.refused), ProcessNoteEditor.noArguments), (.given(ProcessArguments(["a"], isCut: true)), ProcessNoteEditor.noArguments),
                              (.given(ProcessArguments([String(repeating: "x", count: 16_384)])), ProcessNoteEditor.longArguments)] as [(ProcessDetailAnswer<ProcessArguments>, String)] {
            let refused = editor(store, answer: answer)
            refused.tick(true)
            await eventually("said") { refused.message == why }
            XCTAssertFalse(refused.isOnly || refused.isAsking)
        }
    }

    func testAnotherProgramInTheSameProcess() async {
        let store = ProcessNoteStore(file: nil), e = editor(store)
        e.type("of the tool")
        e.move(to: "/opt/next")
        XCTAssertEqual(store.notes.all, [note("/opt/tool", nil, "of the tool")])
        XCTAssertTrue(e.path == "/opt/next" && e.text.isEmpty)
        e.type(String(repeating: "x", count: 2_001))
        e.move(to: nil)
        XCTAssertEqual(e.path, "/opt/next", "the text that could not be saved stays with its program")
        e.type("shorter")
        XCTAssertTrue(e.save())
        XCTAssertTrue(e.path == nil && e.text.isEmpty && !e.canType)
        XCTAssertEqual(store.notes.match("/opt/next", nil)?.comment, "shorter")
        // An answer that comes after the program has changed is of nobody.
        let late = editor(store)
        late.tick(true)
        late.move(to: "/opt/next")
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(late.isOnly || late.isAsking)
        XCTAssertEqual(late.text, "shorter")
    }

    // MARK: in the window

    private func opened(_ store: ProcessNoteStore) throws -> (ProcessDetailWindows, ProcessDetailModel, ProcessDetailNSWindow, ProcessNoteTextView) {
        let windows = ProcessDetailWindows(), fake = DetailFake()
        fake.look = .there(tool, parent: nil)
        windows.present = { _ in }
        windows.rememberFrame = { _, _ in }
        windows.keepFrame = { _ in }
        windows.isCovered = { _ in false }
        windows.makeModel = { row, reading in
            ProcessDetailModel(row: row, reading: reading, source: fake.source, icon: { _, _ in nil }, notes: store, quitting: NotificationCenter(),
                               pause: { _ in try await fake.wait() }, ending: { _ in try await Task.sleep(for: .seconds(3_600)) })
        }
        windows.extLive = true
        addTeardownBlock { @MainActor in windows.extLive = false }
        XCTAssertTrue(windows.open(tool) == nil)
        let model = try XCTUnwrap(windows.model(tool.id)), window = try XCTUnwrap(windows.window(tool.id) as? ProcessDetailNSWindow)
        return (windows, model, window, try field(window))
    }
    private func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }
    private func field(_ window: NSWindow) throws -> ProcessNoteTextView {
        window.contentView?.layoutSubtreeIfNeeded()
        return try XCTUnwrap(views(ProcessNoteTextView.self, in: window.contentView).first)
    }

    func testLeavingTheFieldCommandSAnotherPageAndClosingSave() async throws {
        let store = ProcessNoteStore(file: nil), (windows, model, window, field) = try opened(store)
        func kept() -> String? { store.notes.match("/opt/tool", nil)?.comment }
        XCTAssertTrue(window.makeFirstResponder(field))
        field.insertText("https://example.com", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(kept() == nil && model.note?.isDirty == true)
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertEqual(kept(), "https://example.com")
        XCTAssertTrue(field.textStorage?.attribute(.link, at: 0, effectiveRange: nil) == nil, "never a link")
        XCTAssertFalse(field.isRichText || field.isAutomaticLinkDetectionEnabled || field.isAutomaticDataDetectionEnabled)

        model.note?.type("by the keys")
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
                                                 characters: "s", charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1))
        XCTAssertTrue(field.performKeyEquivalent(with: key))
        XCTAssertEqual(kept(), "by the keys")
        model.note?.type("by the page")
        model.turn(to: .statistics)
        XCTAssertEqual(kept(), "by the page")
        model.turn(to: .general)
        model.note?.type("by closing")
        window.performClose(nil)
        XCTAssertEqual(windows.count, 0)
        XCTAssertEqual(kept(), "by closing")
    }

    /// Undo of the Edit menu goes to the window, whose undo manager outlives the field.
    func testUndoIsAnEditAndNothingIsLeftOfItOnAnotherPage() throws {
        let (_, model, window, field) = try opened(ProcessNoteStore(file: nil)), undo = try XCTUnwrap(window.undoManager)
        func turnTheLoop() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }       // an undo group ends with it
        XCTAssertTrue(window.makeFirstResponder(field))
        field.insertText("one", replacementRange: field.selectedRange())
        turnTheLoop()
        field.breakUndoCoalescing()
        field.insertText(" two", replacementRange: field.selectedRange())
        turnTheLoop()
        XCTAssertEqual(model.note?.text, "one two")
        undo.undo()
        XCTAssertEqual(field.string, "one")
        XCTAssertEqual(model.note?.text, "one", "what the field shows is what is saved")
        turnTheLoop()
        XCTAssertTrue(undo.canUndo)
        model.turn(to: .statistics)
        window.contentView?.layoutSubtreeIfNeeded()
        turnTheLoop()
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(views(ProcessNoteTextView.self, in: window.contentView).isEmpty)
        XCTAssertFalse(undo.canUndo || undo.canRedo, "macOS throws for a text that is gone")
    }

    func testAWindowWhoseTextCannotBeSavedStaysOpenOnce() async throws {
        let store = ProcessNoteStore(file: nil), (windows, model, window, _) = try opened(store)
        model.note?.type(String(repeating: "x", count: 2_001))
        model.turn(to: .threads)
        XCTAssertFalse(window.windowShouldClose(window))
        XCTAssertEqual(model.page, .general, "where the text and the reason are")
        XCTAssertEqual(model.note?.message?.hasSuffix(ProcessNoteEditor.onceMoreCut), true)
        XCTAssertEqual(windows.count, 1)
        XCTAssertTrue(window.windowShouldClose(window))
        XCTAssertTrue(store.notes.all.isEmpty)
    }

    // MARK: #3169

    func testWhatIsTooLongIsCountedAndItsBeginningOutlivesTheField() {
        let center = NotificationCenter(), store = ProcessNoteStore(file: nil), most = String(repeating: "x", count: 2_000)
        put(store, note("/opt/tool", nil, "kept"))
        func kept() -> String? { store.notes.match("/opt/tool", nil)?.comment }
        let e = editor(store, center: center)
        e.type(most)
        XCTAssertTrue(e.message == nil, "exactly at the limit")
        e.type(most + "y")
        XCTAssertEqual(e.message, "1 character too many: a comment has at most 2,000. Shorten it, or only its beginning is kept.")
        e.type(most + "yz")
        XCTAssertEqual(e.message?.hasPrefix("2 characters too many: "), true)
        XCTAssertFalse(e.save())
        XCTAssertEqual(e.text, most + "yz", "leaving the field takes nothing away")
        XCTAssertEqual(kept(), "kept")
        center.post(name: NSApplication.willTerminateNotification, object: nil)
        XCTAssertEqual(kept(), most, "Prosper quits")

        let closing = editor(store)
        closing.type("b" + most)
        closing.stop()
        XCTAssertEqual(kept(), "b" + String(most.dropLast()), "the extension goes off")
        // #3171: 2,000 blanks first: what is kept begins with the first sign that can be seen.
        let blanks = String(repeating: " \n", count: 1_000), blank = editor(store)
        blank.type(blanks + "x" + most)
        XCTAssertEqual(blank.message?.hasPrefix("2,001 characters too many: "), true)
        blank.stop()
        XCTAssertEqual(kept(), most)
        XCTAssertEqual(ProcessNoteStore.fitting(" a" + most), " a" + String(most.dropLast(2)), "a few blanks stay as they are")
        let nothing = editor(store)
        nothing.type(blanks + " ")
        XCTAssertTrue(nothing.message == nil, "only blanks are no comment, whatever their number")
        // One sign alone that is too much: the comment that is kept stays.
        nothing.type("a" + String(repeating: "\u{301}", count: 20_000))
        nothing.stop()
        XCTAssertEqual(kept(), most)
        for blank in ["", " "] {
            let huge = editor(store)
            huge.type(blank + "a" + String(repeating: "\u{301}", count: 20_000) + most)
            huge.stop()
            XCTAssertEqual(kept(), most, "nothing that can be seen fits")
        }
    }

    func testATextBeingTypedStaysAndIsToldOfAnotherOne() {
        let store = ProcessNoteStore(file: nil), e = editor(store)
        put(store, note("/opt/tool", nil, "one"))
        e.type("mine")
        put(store, note("/opt/tool", nil, "one", .red))
        XCTAssertTrue(e.message == nil, "only the colour is another one")
        put(store, note("/opt/tool", nil, "theirs", .red))
        XCTAssertEqual(e.text, "mine")
        XCTAssertEqual(e.message, ProcessNoteEditor.elsewhere)
        e.type("mine too")
        XCTAssertEqual(e.message, ProcessNoteEditor.elsewhere, "the person types on and can still read it")
        e.type(String(repeating: "x", count: 2_001))
        XCTAssertEqual(e.message, ProcessNoteEditor.elsewhere + " " + (ProcessNoteStore.tooMany(e.text) ?? "-"), "both hold")
        XCTAssertFalse(e.save())
        XCTAssertEqual(e.message, ProcessNoteEditor.elsewhere + " " + ProcessNoteStore.tooLong(2_001))
        e.type("mine")
        XCTAssertEqual(e.message, ProcessNoteEditor.elsewhere)
        e.revert()
        XCTAssertEqual(e.text, "theirs", "not the one from before")
        XCTAssertTrue(e.message == nil && !e.isDirty)
        e.type("mine")
        XCTAssertTrue(e.save())
        XCTAssertEqual(store.notes.all, [note("/opt/tool", nil, "mine", .red)])
        XCTAssertTrue(e.message == nil, "its own writing is not another one's")
        e.type("mine again")
        put(store, note("/opt/tool", nil, "theirs", .red))
        XCTAssertEqual(e.message, ProcessNoteEditor.elsewhere)
        XCTAssertTrue(e.save())
        XCTAssertTrue(e.message == nil && store.notes.all == [note("/opt/tool", nil, "mine again", .red)], "saved, it is gone")
        e.type("and on")
        XCTAssertTrue(e.message == nil)
        put(store, note("/opt/tool", nil, "theirs", .red))
        e.type("mine again")
        XCTAssertTrue(e.isDirty, "the text from before, but another one is kept: Revert is there")
        XCTAssertTrue(e.save())
        XCTAssertEqual(store.notes.all.map(\.comment), ["mine again"], "it takes its place, as the line said")
        XCTAssertTrue(e.message == nil && !e.isDirty)
    }

    /// Marked text as an input method sets it; no input method is asked, for the window never has the keys.
    func testAComposedTextKeepsTabAndCommandWAndIsTakenAsItStandsByAnythingElse() throws {
        let store = ProcessNoteStore(file: nil), (windows, model, window, field) = try opened(store)
        func compose(_ text: String) {
            field.setSelectedRange(NSRange(location: field.string.utf16.count, length: 0))
            field.setMarkedText(text, selectedRange: NSRange(location: text.utf16.count, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        func kept() -> String? { store.notes.match("/opt/tool", nil)?.comment }
        XCTAssertTrue(window.makeFirstResponder(field))
        compose("\u{306B}\u{307B}")
        XCTAssertTrue(field.hasMarkedText(), "control")
        XCTAssertEqual(model.note?.text, "", "AppKit does not tell of a composed text, so whoever saves has to settle it")
        field.insertTab(nil)
        field.insertBacktab(nil)
        XCTAssertTrue(window.firstResponder === field && field.hasMarkedText())
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
                                                 characters: "w", charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13))
        XCTAssertTrue(window.performKeyEquivalent(with: key))
        XCTAssertEqual(windows.count, 1)
        XCTAssertTrue(field.hasMarkedText() && kept() == nil)
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertFalse(field.hasMarkedText())
        XCTAssertEqual(kept(), "\u{306B}\u{307B}", "leaving the field")

        XCTAssertTrue(window.makeFirstResponder(field))
        compose("\u{3093}")
        window.performClose(nil)
        XCTAssertEqual(windows.count, 0)
        XCTAssertEqual(kept(), "\u{306B}\u{307B}\u{3093}", "the close button")
    }

    func testWithoutAPathThereIsNoField() throws {
        let e = editor(ProcessNoteStore(file: nil), nil)
        XCTAssertFalse(e.canType)
        e.tick(true)
        XCTAssertFalse(e.isAsking)
        let host = NSHostingView(rootView: ProcessNoteGroup(editor: e).environment(\._accessibilityReduceMotion, true))
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 200)
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(views(ProcessNoteTextView.self, in: host).isEmpty)
    }

    // MARK: pictures

    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        let themes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let themeStore = ThemeStore(defaults: scratchDefaults("3095"), cacheDir: tempDir("3095-themes"))
        themeStore.setAvailable([("dark", "theme-default", ThemeAppearance.dark), ("light", "theme-daylight", .light)].map {
            ThemeDescriptor(id: $0.0, title: $0.0, appearance: $0.2, extensionID: "test", jsonPath: themes.appendingPathComponent("\($0.1)/theme.json"))
        })
        for theme in ["dark", "light"] {
            themeStore.select(id: theme)
            NSApplication.shared.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
            let store = ProcessNoteStore(file: nil), colors = ProcessHighlight.allCases
            var rows = [fakeProcess(1, name: "launcher", path: "/sbin/launcher")]
            for n in 0..<32 { rows.append(fakeProcess(Int32(100 + n), parent: 1, name: "api \(n)", path: n % 5 == 4 ? "/usr/libexec/api\(n)" : "/opt/api\(n)")) }
            store.change { all in
                for n in 0..<32 where n % 5 != 4 { all.set(note("/opt/api\(n)", nil, n % 2 == 0 ? "Answers the shop, restart it after midnight only" : "", colors[(n - n / 5) % 6])) }
                return nil
            }
            let feed = ProcessFeed(rows), model = feed.model(columns: [.name, .pid, .cpu, .memory, .user, .comment], coloursOff: [], notes: store)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 640), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: ProcessInspectorView(model: model).environment(\._accessibilityReduceMotion, true))
            window.contentView?.appearance = NSApp?.appearance
            model.start()
            await eventually("first") { feed.waits.count == 1 }
            model.choice.openColours()
            try await save(window, dir.appendingPathComponent("look-\(theme)-highlight.png"))
            model.stop()
            window.contentView = nil

            guard theme == "dark" else { continue }
            let kept = ProcessNoteStore(file: nil)
            put(kept, note("/opt/tool", secret, "Answers the shop.\nRestart it after midnight only."))
            let (_, detail, own, _) = try opened(kept)
            await eventually("known") { detail.note?.isOnly == true }
            detail.note?.type("Answers the shop.\nRestart it after midnight only.\nAsk the night shift first.")
            own.contentView?.appearance = NSApp?.appearance
            own.setContentSize(NSSize(width: 776, height: 640))
            try await save(own, dir.appendingPathComponent("look-dark-comment.png"))
        }
    }
    private func save(_ window: NSWindow, _ file: URL) async throws {
        let view = try XCTUnwrap(window.contentView)
        for _ in 0..<8 { view.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
        let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width) * 2, pixelsHigh: Int(view.bounds.height) * 2, bitsPerSample: 8,
                                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        picture.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: picture)
        try picture.representation(using: .png, properties: [:])?.write(to: file)
    }
}
