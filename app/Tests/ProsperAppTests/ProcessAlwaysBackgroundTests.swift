import AppKit
import Combine
import StatsCore
import XCTest
@testable import ProsperApp

/// #3183: "Always in Background" in the row menu, on the page General and in the window. No real process is asked about.
@MainActor
final class ProcessAlwaysBackgroundTests: XCTestCase {
    private let tool = fakeProcess(7, name: "tool", path: "/opt/tool"), other = fakeProcess(8, name: "other", path: "/opt/other")
    private let session = fakeProcess(9, name: "session", path: "/opt/session"), nameless = fakeProcess(10, name: "hidden", path: nil)
    private let secret = ["tool", "--token=hunter2"]

    private func rule(_ path: String, _ arguments: [String]? = nil, comment: String = "", isOn: Bool = true) -> ProcessNote {
        var note = ProcessNote(.init(path: path, arguments: arguments))
        (note.comment, note.isAlwaysInBackground) = (comment, isOn)
        return note
    }
    private func put(_ store: ProcessNoteStore, _ notes: ProcessNote..., file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(store.change { $0.set(notes); return nil }, nil, file: file, line: line)
    }

    /// Which programs still run, for the start time that is read again.
    private final class Living: @unchecked Sendable { var gone = Set<pid_t>() }
    private func started(_ store: ProcessNoteStore, _ living: Living = Living(), arguments: [String]? = nil, hold: DispatchSemaphore? = nil) async -> (ProcessFeed, ProcessInspectorModel) {
        let rows = [tool, other, session, nameless], feed = ProcessFeed(rows)
        let signals = ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in XCTFail("a signal"); return "a test" },
                                     start: { pid in living.gone.contains(pid) ? nil : rows.first { $0.id.pid == pid }?.id.startedMicroseconds },
                                     suspendRefusal: { _ in nil }, setSuspended: { _, _, _ in XCTFail("a signal"); return "a test" })
        let model = feed.model(signals: signals, notes: store, readArguments: { _ in _ = hold?.wait(timeout: .now() + 10); return arguments.map { .given(ProcessArguments($0)) } ?? .not(.refused) })
        model.backgroundRefusal = { $0.path == nil ? "macOS does not tell the program's file" : $0.id.pid == 9 ? "it runs in one of Prosper's sessions" : nil }
        addTeardownBlock { @MainActor in feed.held = false; model.stop() }
        model.start()
        await eventually("first") { feed.waits.count == 1 }
        return (feed, model)
    }
    private func item(_ model: ProcessInspectorModel, _ rows: ProcessRow...) throws -> ProcessMenuItem {
        try XCTUnwrap(ProcessTableController.rowMenu(rows.map(\.id), model.actions).items.first { $0.title == "Always in Background" } as? ProcessMenuItem)
    }

    // MARK: the row menu

    func testItStandsUnderBackgroundWithItsTick() async throws {
        let store = ProcessNoteStore(file: nil), (feed, model) = await started(store)
        let titles = ProcessTableController.rowMenu([tool.id], model.actions).items.map(\.title)
        let place = try XCTUnwrap(titles.firstIndex(of: "Background"))
        XCTAssertEqual(Array(titles.dropFirst(place).prefix(4)), ["Background", "Always in Background", "Highlight", "Collapse by Default"])
        XCTAssertEqual(try item(model, tool).toolTip, "Each time this program starts, as long as Prosper runs. What it starts is slower too.")
        XCTAssertEqual(try item(model, tool, other).state, .off)
        try item(model, tool).press()
        XCTAssertEqual(store.notes.all, [rule("/opt/tool")])
        XCTAssertEqual(feed.said.last, "Always in the background, on")
        XCTAssertEqual(try item(model, tool).state, .on)
        XCTAssertEqual(try item(model, tool, other).state, .mixed)
        try item(model, tool, other).press()
        XCTAssertEqual(store.notes.all.map(\.isAlwaysInBackground), [true, true])
        try item(model, tool, other).press()
        XCTAssertTrue(store.notes.all.isEmpty)
        XCTAssertEqual(feed.said.last, "Always in the background, off")
    }

    /// For the eye, only with PROSPER_RENDER_DIR. A real menu cannot be drawn without opening it, so its lines are written out.
    func testTheMenuAsText() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        let store = ProcessNoteStore(file: nil), (_, model) = await started(store)
        put(store, rule("/opt/tool"))
        var lines: [String] = []
        for (name, rows) in [("one with the rule", [tool]), ("two, one with the rule", [tool, other]), ("in a session", [session])] {
            lines.append("== \(name)")
            for item in ProcessTableController.rowMenu(rows.map(\.id), model.actions).items {
                let mark = item.state == .on ? "v" : item.state == .mixed ? "-" : " ", grey = item.isEnabled ? "" : "  (grey)"
                let tip = item.title == "Always in Background" ? "    tooltip: \(item.toolTip ?? "")" : ""
                lines.append(item.isSeparatorItem ? "    ----" : "  \(mark) \(item.title)\(grey)\(tip)")
            }
        }
        try lines.joined(separator: "\n").write(to: dir.appendingPathComponent("row-menu.txt"), atomically: true, encoding: .utf8)
    }

    func testTheRefusedOnesAreSaidAndTheOthersGetIt() async throws {
        let store = ProcessNoteStore(file: nil), (_, model) = await started(store)
        for (row, why) in [(session, "it runs in one of Prosper's sessions"), (nameless, "macOS does not tell the program's file")] {
            let entry = try item(model, row)
            XCTAssertFalse(entry.isEnabled)
            XCTAssertEqual(entry.toolTip, "Always in Background is not possible: " + why)
        }
        try item(model, tool, session).press()
        XCTAssertEqual(store.notes.all, [rule("/opt/tool")])
        XCTAssertEqual(model.actions.notes.map(\.text), ["session (9) was left alone: it runs in one of Prosper's sessions"])
        XCTAssertEqual(try item(model, tool, session).state, .on, "a refused one does not keep the tick from being whole")
        put(store, rule("/opt/session"))
        XCTAssertTrue(try item(model, session).isEnabled, "a rule that is there can be taken away")
        try item(model, session).press()
        XCTAssertEqual(store.notes.all, [rule("/opt/tool")])
    }

    func testAProgramThatEndsWhileTheMenuIsOpen() async throws {
        let store = ProcessNoteStore(file: nil), living = Living(), (_, model) = await started(store, living)
        let on = try item(model, tool)
        living.gone = [7]
        on.press()
        XCTAssertTrue(store.notes.all.isEmpty)
        XCTAssertEqual(model.actions.notes.map(\.text), ["tool (7) was left alone: it has ended"])
        put(store, rule("/opt/tool"))
        try item(model, tool).press()
        XCTAssertTrue(store.notes.all.isEmpty, "its rule can still be taken away")
        living.gone = []
        let late = try item(model, tool)
        model.stop()
        late.press()
        XCTAssertTrue(store.notes.all.isEmpty, "the window is closed")
    }

    func testItGoesToTheEntryOfTheRow() async throws {
        let store = ProcessNoteStore(file: nil)
        put(store, rule("/opt/tool", secret, comment: "mine", isOn: false))
        let id = tool.id, (feed, model) = await started(store, arguments: secret)
        await eventually("its arguments are known") { model.noteTargets([id]).first?.key.arguments != nil }
        try item(model, tool).press()
        XCTAssertEqual(store.notes.all, [rule("/opt/tool", secret, comment: "mine")], "the exact one")
        // A comment on the exact entry does not switch the general rule off, so the tick is there and can be taken away.
        put(store, rule("/opt/tool", secret, comment: "mine", isOn: false), rule("/opt/tool"))
        XCTAssertEqual(try item(model, tool).state, .on)
        try item(model, tool).press()
        XCTAssertEqual(store.notes.all, [rule("/opt/tool", secret, comment: "mine", isOn: false)])
        XCTAssertFalse((feed.said + model.actions.notes.map(\.text)).contains { $0.contains("hunter2") })
    }

    func testWhileItsArgumentsAreReadNoRuleIsSet() async throws {
        let store = ProcessNoteStore(file: nil), hold = DispatchSemaphore(value: 0)
        put(store, rule("/opt/tool", secret, comment: "mine", isOn: false))
        let (_, model) = await started(store, arguments: secret, hold: hold)
        defer { hold.signal() }
        let entry = try item(model, tool)
        XCTAssertFalse(entry.isEnabled)
        XCTAssertEqual(entry.toolTip, "Always in Background is not possible: its arguments are still being read")
        try item(model, tool, other).press()
        XCTAssertEqual(store.notes.all, [rule("/opt/tool", secret, comment: "mine", isOn: false), rule("/opt/other")])
        XCTAssertEqual(model.actions.notes.map(\.text), ["tool (7) was left alone: its arguments are still being read"])
    }

    /// The rule goes to the program that the menu was opened for, not to the one that took its place.
    func testAnotherProgramInTheSameProcessWhileTheMenuIsOpen() async throws {
        let store = ProcessNoteStore(file: nil), (feed, model) = await started(store), open = try item(model, tool)
        feed.rows = [fakeProcess(7, name: "next", path: "/opt/next"), other]
        feed.go()
        let id = tool.id
        await eventually("the other program") { model.backgroundTargets([id]).first?.row.path == "/opt/next" }
        open.press()
        XCTAssertEqual(store.notes.all, [rule("/opt/tool")])
    }

    func testAWriteThatFailsSaysWhyAndNothingElse() async throws {
        let folder = tempDir(), store = ProcessNoteStore(file: folder.appendingPathComponent("notes.json")), (feed, model) = await started(store)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        let before = feed.said.count
        try item(model, tool, session).press()
        XCTAssertTrue(store.notes.all.isEmpty)
        XCTAssertEqual(model.actions.notes.map { $0.text.contains("Not saved: ") }, [true], "\(model.actions.notes.map(\.text))")
        XCTAssertFalse(feed.said.dropFirst(before).contains { $0.contains("Always in the background, on") })
        XCTAssertEqual(try item(model, tool).state, .off)
    }

    // MARK: the page General

    func testTheWayBackIsRefusedWhileTheGeneralEntryHasAComment() async {
        let store = ProcessNoteStore(file: nil), answer = secret, all = [rule("/opt/tool", comment: "theirs", isOn: false), rule("/opt/tool", secret, comment: "mine")]
        XCTAssertEqual(store.change { $0.set(all); return nil }, nil)
        let editor = ProcessNoteEditor(store: store, path: "/opt/tool", quitting: NotificationCenter()) { .given(ProcessArguments(answer)) }
        await eventually("read") { editor.isOnly && editor.text == "mine" }
        editor.tick(false)
        XCTAssertFalse(editor.save())
        XCTAssertEqual(editor.message, ProcessNoteEditor.taken)
        XCTAssertEqual(Set(store.notes.all.map { "\($0.comment) \($0.isAlwaysInBackground)" }), ["theirs false", "mine true"], "the rule stays exact")
    }

    func testOnlyWithTheseArgumentsMovesTheRuleAndBack() async {
        let store = ProcessNoteStore(file: nil), answer = secret
        put(store, rule("/opt/tool", comment: "mine"))
        let editor = ProcessNoteEditor(store: store, path: "/opt/tool", quitting: NotificationCenter()) { .given(ProcessArguments(answer)) }
        var changes = 0
        let watch = store.changes.sink { changes += 1 }
        defer { watch.cancel() }
        editor.tick(true)
        await eventually("read") { editor.isOnly }
        XCTAssertTrue(editor.save())
        XCTAssertEqual(store.notes.all, [rule("/opt/tool", secret, comment: "mine")], "and not for the others any more")
        editor.tick(false)
        XCTAssertTrue(editor.save())
        XCTAssertEqual(store.notes.all, [rule("/opt/tool", comment: "mine")])
        XCTAssertEqual(changes, 2, "one step each")
    }

    // MARK: the window

    func testTheWindowHasTheColumnTheMenuAndTheWayBack() throws {
        let store = ProcessNoteStore(file: nil)
        put(store, rule("/opt/tool"), rule("/bin/zsh", comment: "shell", isOn: false), rule("/opt/plain", comment: "words", isOn: false))
        let model = ProcessNoteList(store: store)
        var spoken: [String] = []
        model.announce = { spoken.append($0) }
        defer { model.stop() }
        func row(_ name: String) throws -> PlainListRow { try XCTUnwrap(model.list.visible.first { $0.cells.first?.text == name }) }
        func entry(_ names: String...) throws -> ProcessMenuItem {
            try XCTUnwrap(model.list.items?(try names.map(row)).first { $0.title == "Always in Background" } as? ProcessMenuItem)
        }
        let column = try XCTUnwrap(ProcessNoteList.columns.firstIndex { $0.id == "background" })
        XCTAssertEqual(try row("tool").cells.dropFirst(column).first?.text, "Always")
        XCTAssertTrue(try row("tool").spoken.contains("always in background"))
        model.list.filter = "always"
        XCTAssertEqual(model.list.visible.compactMap { $0.cells.first?.text }, ["tool"])
        model.list.filter = ""

        XCTAssertFalse(try entry("zsh").isEnabled)
        XCTAssertEqual(try entry("zsh").toolTip, "Always in Background is not possible: it is part of macOS")
        try entry("zsh", "plain").press()
        XCTAssertEqual(model.said, "zsh was left alone: it is part of macOS")
        XCTAssertEqual(spoken.last, "Always in the background, on. zsh was left alone: it is part of macOS")
        XCTAssertEqual(store.notes.all.map(\.isAlwaysInBackground), [true, false, true])

        try entry("tool").press()
        XCTAssertTrue(store.notes.note(.init(path: "/opt/tool")) == nil, "it had only the rule")
        XCTAssertTrue(model.undo())
        XCTAssertEqual(store.notes.note(.init(path: "/opt/tool")), rule("/opt/tool"))
        model.remove([try row("plain")])
        XCTAssertTrue(model.undo())
        XCTAssertEqual(store.notes.note(.init(path: "/opt/plain")), rule("/opt/plain", comment: "words"))
    }

    func testMoreThanThreeThatMayNotAreCounted() throws {
        let store = ProcessNoteStore(file: nil), names = ["cat", "ls", "sh", "zsh"]
        XCTAssertEqual(store.change { $0.set(names.map { self.rule("/bin/" + $0, comment: "x", isOn: false) } + [self.rule("/opt/tool", comment: "x", isOn: false)]); return nil }, nil)
        let model = ProcessNoteList(store: store)
        defer { model.stop() }
        model.toggleBackground(model.list.visible)
        XCTAssertEqual(model.said, "4 entries were left alone")
        XCTAssertEqual(store.notes.all.filter(\.isAlwaysInBackground).map(\.key.path), ["/opt/tool"])
    }

    /// The main window asks the owner's keeper why, and the window of the entries follows its trouble.
    func testTheOwnersKeeperIsAskedAndHeard() throws {
        let main = ProcessInspectorWindow(), feed = ProcessFeed([])
        main.present = { _ in }
        main.rememberFrame = { _ in }
        main.isCovered = { _ in false }
        main.makeModel = { feed.model() }
        main.notes.present = { _ in }
        main.notes.rememberFrame = { _ in }
        main.notes.isOnTop = { false }
        main.notes.makeModel = { ProcessNoteList(store: ProcessNoteStore(file: nil)) }
        main.extLive = true
        defer { main.extLive = false }
        XCTAssertTrue(main.show())
        XCTAssertEqual(try XCTUnwrap(main.model).backgroundRefusal(tool), "the Process Inspector is off", "a row's own keeper never goes live")
        let trouble = CurrentValueSubject<String?, Never>("Not now.")
        main.notes.trouble = trouble.eraseToAnyPublisher()
        XCTAssertTrue(main.notes.open())
        XCTAssertEqual(main.notes.model?.trouble, "Not now.")
        let text = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/ProsperApp/ProcessWindow/ProcessInspectorWindow.swift").standardizedFileURL, encoding: .utf8)
        XCTAssertTrue(text.contains("notes.trouble = background.$trouble"))
    }

    func testTheKeepersTroubleIsShownUntilTheWindowCloses() {
        let model = ProcessNoteList(store: ProcessNoteStore(file: nil)), trouble = CurrentValueSubject<String?, Never>("Not now.")
        model.follow(trouble: trouble.eraseToAnyPublisher())
        XCTAssertEqual(model.trouble, "Not now.")
        trouble.send(nil)
        XCTAssertTrue(model.trouble == nil)
        model.stop()
        trouble.send("Late.")
        XCTAssertTrue(model.trouble == nil)
    }
}
