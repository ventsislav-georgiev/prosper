import Foundation
import ProsperCore
@testable import ProsperWinKit
import XCTest

/// #2571 (W7): the clipboard history list's model and its paste path, over a fake store and recorders. No window, no
/// clipboard, no SetForegroundWindow and no SendInput: plain Swift, run on the Mac and on the Windows runner.
@MainActor
final class ClipboardListTests: XCTestCase {
    /// Rows in memory; pin and delete are recorded and applied, as the real store applies them.
    final class FakeStore: ClipboardListStore {
        var items: [ClipboardItem]
        private(set) var pinCalls: [UUID] = []
        private(set) var deleteCalls: [UUID] = []

        init(_ items: [ClipboardItem]) {
            self.items = items
        }

        func togglePin(_ item: ClipboardItem) {
            pinCalls.append(item.id)
            if let index = items.firstIndex(where: { $0.id == item.id }) { items[index].pinned.toggle() }
        }

        func delete(_ item: ClipboardItem) {
            deleteCalls.append(item.id)
            items.removeAll { $0.id == item.id }
        }

        /// #2598: recorded only (the real store's move is `testRealStorePastedRowMovesToTheTop`).
        private(set) var pastedCalls: [UUID] = []
        private(set) var pastedDates: [Date] = []
        func movePastedToTop(_ item: ClipboardItem, at date: Date) {
            pastedCalls.append(item.id)
            pastedDates.append(date)
        }
    }

    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? calendar.timeZone
        return calendar
    }

    private func row(_ preview: String, _ kind: ClipboardKind = .text, minutesAgo: Double = 1,
                     pinned: Bool = false) -> ClipboardItem {
        ClipboardItem(id: UUID(), kind: kind, createdAt: Self.now.addingTimeInterval(-minutesAgo * 60), preview: preview,
                      byteCount: preview.utf8.count, blobFile: nil, sourcePath: nil, fileName: nil, pinned: pinned)
    }

    private func model(_ store: FakeStore) -> ClipboardListModel {
        ClipboardListModel(store: store, now: { Self.now }, calendar: Self.utc)
    }

    /// The window's side of the session, as a log: the copy and the hide interleaved with the recorder's calls.
    private final class Harness {
        var events: [String] = []
        var reports: [String] = []
        var copyResult = true
    }

    private func makeSession(_ store: FakeStore, foreground: Int = 0x1234,
                         harness: Harness) -> (ClipboardListSession, ClipboardPasteRecorder) {
        let recorder = ClipboardPasteRecorder(foreground: foreground)
        recorder.log = { harness.events.append($0) }
        let session = ClipboardListSession(model: model(store), system: recorder) { item in
            harness.events.append("copy \(item.preview)")
            return harness.copyResult
        }
        session.hideWindow = { harness.events.append("hide") }
        session.report = { harness.reports.append($0) }
        return (session, recorder)
    }

    /// The search keeps only the rows whose text holds it; the kind filter only that kind; both together intersect;
    /// Tab steps C3's cycle (all, then text).
    func testSearchAndFilterNarrowTheRows() {
        let store = FakeStore([row("alpha one"), row("https://example.com/beta", .link), row("beta notes"),
                               row("#ff0000", .color)])
        let list = model(store)
        XCTAssertEqual(list.rows.count, 4)
        list.setQuery("beta")
        XCTAssertEqual(Set(list.rows.map(\.preview)), ["https://example.com/beta", "beta notes"])
        list.setFilter(.link)
        XCTAssertEqual(list.rows.map(\.preview), ["https://example.com/beta"])
        list.setQuery("")
        XCTAssertEqual(list.rows.map(\.preview), ["https://example.com/beta"], "the filter alone keeps the link")
        list.setFilter(nil)
        XCTAssertEqual(list.action(for: .nextFilter), ClipboardListAction.none)
        XCTAssertTrue(list.filter == .text)
        XCTAssertEqual(Set(list.rows.map(\.preview)), ["alpha one", "beta notes"])
        XCTAssertTrue(list.filterLine.contains("[Text]"))
        list.setQuery("nothing like this")
        XCTAssertEqual(list.rows.count, 0)
        XCTAssertEqual(list.rowLines, ["No matches"])
        XCTAssertTrue(list.selection == nil)
    }

    /// A pinned row is listed first whatever its date (C3's Pinned section), even when the store lists it last.
    func testPinnedRowsStayFirst() {
        let pinned = row("old pinned", minutesAgo: 60 * 24 * 40, pinned: true)
        let store = FakeStore([row("newest"), row("older", minutesAgo: 30), pinned])
        let list = model(store)
        XCTAssertEqual(list.rows.first?.id, pinned.id)
        XCTAssertTrue(list.groups.first?.section == .pinned)
        XCTAssertEqual(list.rows.map(\.preview), ["old pinned", "newest", "older"])
        XCTAssertEqual(list.rowLines.first, "> 1. [text] * old pinned")
        XCTAssertEqual(list.rowLines.last, "  3. [text] older")
    }

    /// Enter copies the selected row, then hides the list, then restores the window remembered at show (not the one in
    /// front at Enter) and sends one Ctrl+V batch, every event tagged 'PROS'.
    func testEnterCopiesThenPastesIntoTheRememberedWindow() {
        let store = FakeStore([row("first"), row("second", minutesAgo: 2)])
        let harness = Harness()
        let (session, recorder) = makeSession(store, foreground: 0x1234, harness: harness)
        session.willShow()
        recorder.foreground = 0x9999  // the list itself is in front by Enter time
        session.key(.down)
        let action = session.key(.enter)
        XCTAssertEqual(action, .copyAndPaste(store.items.last ?? row("missing")))
        XCTAssertEqual(harness.events, ["foreground", "copy second", "hide", "restore \(0x1234)", "send 4"])
        XCTAssertEqual(recorder.restored, [0x1234])
        XCTAssertEqual(recorder.batches.count, 1)
        let batch = recorder.batches.last ?? []
        XCTAssertEqual(batch, ClipboardListSession.pasteKeys)
        XCTAssertEqual(batch.map(\.code), [.virtualKey(0x11), .virtualKey(0x56), .virtualKey(0x56), .virtualKey(0x11)])
        XCTAssertEqual(batch.map(\.keyUp), [false, false, true, true])
        XCTAssertTrue(batch.allSatisfy { $0.extraInfo == WindowsSnippetKeyboard.ownEventTag }, "untagged paste events")
        XCTAssertEqual(harness.reports, [])
        XCTAssertTrue(session.pasteTarget == nil, "the target is used once")
    }

    /// SetForegroundWindow on the remembered window refused: the row is copied and the list hidden, but no Ctrl+V is
    /// sent, and the refusal is reported.
    func testRefusedRestoreCopiesOnlyAndReports() {
        let store = FakeStore([row("only")])
        let harness = Harness()
        let (session, recorder) = makeSession(store, harness: harness)
        recorder.refuseRestore = true
        session.willShow()
        let item = store.items.first ?? row("missing")
        XCTAssertEqual(session.copyAndPaste(item), .copiedOnly)
        XCTAssertEqual(harness.events, ["foreground", "copy only", "hide", "restore \(0x1234)"])
        XCTAssertEqual(recorder.batches.count, 0)
        XCTAssertEqual(harness.reports.count, 1)
        XCTAssertTrue(harness.reports.first?.contains("refused") == true)
    }

    /// No window in front at show, or only the list itself: nothing to paste into; copied only, reported.
    func testNoPreviousWindowCopiesOnly() {
        for front in [0, 0x4242] {
            let store = FakeStore([row("only")])
            let harness = Harness()
            let (session, recorder) = makeSession(store, foreground: front, harness: harness)
            session.ownWindow = 0x4242
            session.willShow()
            XCTAssertTrue(session.pasteTarget == nil, "front \(front)")
            session.key(.enter)
            XCTAssertEqual(recorder.restored, [], "front \(front)")
            XCTAssertEqual(recorder.batches.count, 0, "front \(front)")
            XCTAssertEqual(harness.reports.count, 1, "front \(front)")
        }
    }

    /// A failed copy (busy clipboard, an image row) leaves the list open: no hide, no restore, no paste; reported.
    func testFailedCopyStaysOpen() {
        let store = FakeStore([row("only")])
        let harness = Harness()
        harness.copyResult = false
        let (session, recorder) = makeSession(store, harness: harness)
        session.willShow()
        session.key(.enter)
        XCTAssertEqual(harness.events, ["foreground", "copy only"])
        XCTAssertEqual(recorder.calls, ["foreground"])
        XCTAssertEqual(harness.reports.count, 1)
        XCTAssertTrue(session.pasteTarget == 0x1234, "still open, the target is kept")
    }

    /// Ctrl+P toggles the selected row's pin through the store: pinned, it moves first; again, it is unpinned.
    func testCtrlPTogglesThePinThroughTheStore() {
        let store = FakeStore([row("newest"), row("second", minutesAgo: 2)])
        let list = model(store)
        list.moveSelection(by: 1)
        let second = list.selectedItem ?? row("missing")
        XCTAssertEqual(second.preview, "second")
        XCTAssertEqual(list.action(for: .togglePin), .pinToggled(second))
        XCTAssertEqual(store.pinCalls, [second.id])
        XCTAssertEqual(list.rows.first?.id, second.id, "pinned rows come first")
        XCTAssertTrue(list.rows.first?.pinned == true)
        XCTAssertEqual(list.selection, second.id, "the selection follows the row")
        XCTAssertEqual(list.action(for: .togglePin), .pinToggled(second))
        XCTAssertEqual(store.pinCalls, [second.id, second.id])
        XCTAssertTrue(store.items.allSatisfy { !$0.pinned })
        XCTAssertEqual(list.rows.map(\.preview), ["newest", "second"])
    }

    /// Delete removes the selected row through the store; the selection moves to the next row (C3's afterDelete),
    /// and on the last row to the one above.
    func testDeleteRemovesTheRowThroughTheStore() {
        let store = FakeStore([row("a"), row("b", minutesAgo: 2), row("c", minutesAgo: 3)])
        let list = model(store)
        list.moveSelection(by: 1)
        let b = list.selectedItem ?? row("missing")
        XCTAssertEqual(list.action(for: .delete), .deleted(b))
        XCTAssertEqual(store.deleteCalls, [b.id])
        XCTAssertEqual(list.rows.map(\.preview), ["a", "c"])
        XCTAssertEqual(list.selectedItem?.preview, "c")
        let c = list.selectedItem ?? row("missing")
        XCTAssertEqual(list.action(for: .delete), .deleted(c))
        XCTAssertEqual(list.selectedItem?.preview, "a")
        let a = list.selectedItem ?? row("missing")
        XCTAssertEqual(list.action(for: .delete), .deleted(a))
        XCTAssertEqual(list.rows.count, 0)
        XCTAssertEqual(list.action(for: .delete), ClipboardListAction.none, "nothing left to delete")
        XCTAssertEqual(store.deleteCalls.count, 3)
        XCTAssertEqual(list.rowLines, ["No clipboard history yet"])
    }

    /// Esc hides the list: no copy, no restore, no paste.
    func testEscHides() {
        let store = FakeStore([row("only")])
        let harness = Harness()
        let (session, recorder) = makeSession(store, harness: harness)
        session.willShow()
        XCTAssertEqual(session.key(.escape), .hide)
        XCTAssertEqual(harness.events, ["foreground", "hide"])
        XCTAssertEqual(recorder.batches.count, 0)
    }

    /// SetForegroundWindow refused for the list itself at show (QA q1583 n2): hidden again, reported.
    func testRefusedActivationHidesAndReports() {
        let store = FakeStore([row("only")])
        let harness = Harness()
        let (session, _) = makeSession(store, harness: harness)
        session.willShow()
        session.activationRefused()
        XCTAssertEqual(harness.events, ["foreground", "hide"])
        XCTAssertEqual(harness.reports.count, 1)
    }

    /// Up and Down stay inside the rows; past 12 rows the drawn window scrolls so the selection is drawn, and each line
    /// carries the row's index in the whole list.
    func testSelectionScrollsAndStaysInside() {
        let store = FakeStore((0..<20).map { row("row \($0)", minutesAgo: Double($0 + 1)) })
        let list = model(store)
        list.moveSelection(by: -1)
        XCTAssertEqual(list.selectedIndex, 0)
        for _ in 0..<15 { list.moveSelection(by: 1) }
        XCTAssertEqual(list.selectedIndex, 15)
        XCTAssertEqual(list.firstVisible, 4)
        XCTAssertEqual(list.rowLines.count, ClipboardListModel.maxVisibleRows)
        XCTAssertEqual(list.rowLines.last, "> 16. [text] row 15")
        for _ in 0..<10 { list.moveSelection(by: 1) }
        XCTAssertEqual(list.selectedIndex, 19)
        for _ in 0..<19 { list.moveSelection(by: -1) }
        XCTAssertEqual(list.firstVisible, 0)
        XCTAssertEqual(list.rowLines.first, "> 1. [text] row 0")
    }

    /// willShow reads the store again and starts empty: no query, all kinds, the first row selected.
    func testWillShowResetsQueryFilterAndRereadsTheStore() {
        let store = FakeStore([row("one")])
        let list = model(store)
        list.setQuery("zzz")
        list.setFilter(.link)
        store.items.insert(row("fresh", minutesAgo: 0), at: 0)
        list.willShow()
        XCTAssertEqual(list.query, "")
        XCTAssertTrue(list.filter == nil)
        XCTAssertEqual(list.rows.map(\.preview), ["fresh", "one"])
        XCTAssertEqual(list.selectedItem?.preview, "fresh")
    }

    /// A long or multi-line title is drawn on one line and cut.
    func testRowTitleIsOneLineAndCut() {
        let item = row("line one\nline two\tend")
        XCTAssertEqual(ClipboardListModel.title(of: item), "line one line two end")
        let long = row(String(repeating: "x", count: 400))
        XCTAssertEqual(ClipboardListModel.title(of: long).count, ClipboardListModel.maxTitleLength)
    }

    /// ClipboardStore itself is the list's store: pin and delete reach a real (temp) store.
    func testRealStorePinAndDelete() throws {
        let store = ClipboardStore(dir: try tempFolder(), keySource: { ClipboardCrypto.key(secret: "fake-test-secret") },
                                   maxItems: { 50 })
        store.addText("first text")
        store.addText("second text")
        let list = ClipboardListModel(store: store)
        XCTAssertEqual(list.rows.count, 2)
        list.moveSelection(by: 1)
        let older = list.selectedItem ?? row("missing")
        _ = list.action(for: .togglePin)
        XCTAssertTrue(store.items.first { $0.id == older.id }?.pinned == true)
        XCTAssertEqual(list.rows.first?.id, older.id)
        _ = list.action(for: .delete)
        XCTAssertEqual(store.items.count, 1)
        XCTAssertFalse(store.items.contains { $0.id == older.id })
    }

    /// #2598 (W7 ordering): Enter on a row moves it to the top of the store (at the model's now) once its copy
    /// succeeded; a failed copy moves nothing.
    func testHistoryPasteMovesTheItemToTheTop() {
        let store = FakeStore([row("first"), row("second", minutesAgo: 2)])
        let harness = Harness()
        let (session, _) = makeSession(store, harness: harness)
        session.willShow()
        session.key(.down)
        let second = session.model.selectedItem ?? row("missing")
        XCTAssertEqual(second.preview, "second")
        harness.copyResult = false
        session.key(.enter)
        XCTAssertEqual(store.pastedCalls, [], "a failed copy moved the row")
        harness.copyResult = true
        session.key(.enter)
        XCTAssertEqual(store.pastedCalls, [second.id])
        XCTAssertEqual(store.pastedDates, [Self.now])
    }

    /// #2598 (W7 ordering): on a real (temp) ClipboardStore the pasted older row is the newest afterwards, through the
    /// store's `dedupe(sha256:kind:date:)`, and the list shows it first on its next show.
    func testRealStorePastedRowMovesToTheTop() throws {
        let store = ClipboardStore(dir: try tempFolder(), keySource: { ClipboardCrypto.key(secret: "fake-test-secret") },
                                   maxItems: { 50 })
        store.addText("older text")
        store.addText("newer text")
        let list = ClipboardListModel(store: store)
        let session = ClipboardListSession(model: list, system: ClipboardPasteRecorder(foreground: 0x1234)) { _ in true }
        session.willShow()
        session.key(.down)
        let older = list.selectedItem ?? row("missing")
        XCTAssertEqual(store.text(for: older), "older text")
        XCTAssertEqual(session.key(.enter), .copyAndPaste(older))
        XCTAssertEqual(store.items.first?.id, older.id, "the pasted row is the store's newest")
        XCTAssertEqual(store.items.count, 2, "moved, not added")
        session.willShow()
        XCTAssertEqual(list.rows.first?.id, older.id)
    }

    /// #2598 (QA q1589 n1): a plain Delete in the middle of the search text is the edit's (a forward delete of a
    /// character), never a row removal; with the search empty or the caret at its end, or with Shift or Ctrl held,
    /// it removes the selected row.
    func testDeleteRemovesARowOnlyWhenTheSearchHasNothingToDelete() {
        let delete = ClipboardListKeys.deleteKey
        let midQuery = ClipboardListKeyContext(queryEmpty: false, caretAtEnd: false)
        XCTAssertTrue(ClipboardListKeys.key(virtualKey: delete, context: midQuery) == nil,
                      "a plain Delete inside the query removed a row")
        XCTAssertEqual(ClipboardListKeys.key(virtualKey: delete, context: ClipboardListKeyContext()), .delete,
                       "empty search")
        XCTAssertEqual(ClipboardListKeys.key(virtualKey: delete,
                                             context: ClipboardListKeyContext(queryEmpty: false, caretAtEnd: true)),
                       .delete, "caret at the end")
        var shifted = midQuery
        shifted.shift = true
        XCTAssertEqual(ClipboardListKeys.key(virtualKey: delete, context: shifted), .delete, "Shift+Delete")
        var controlled = midQuery
        controlled.control = true
        XCTAssertEqual(ClipboardListKeys.key(virtualKey: delete, context: controlled), .delete, "Ctrl+Delete")
    }

    /// #2598 (QA q1589 n5): Enter with Shift or Alt held is not the list's Enter (no copy and paste); plain Enter and
    /// the other keys map as before.
    func testShiftOrAltEnterIsNotAPaste() {
        let enter = ClipboardListKeys.returnKey
        XCTAssertEqual(ClipboardListKeys.key(virtualKey: enter, context: ClipboardListKeyContext()), .enter)
        XCTAssertTrue(ClipboardListKeys.key(virtualKey: enter, context: ClipboardListKeyContext(shift: true)) == nil,
                      "Shift+Enter pasted")
        XCTAssertTrue(ClipboardListKeys.key(virtualKey: enter, context: ClipboardListKeyContext(alt: true)) == nil,
                      "Alt+Enter pasted")
        XCTAssertEqual(ClipboardListKeys.key(virtualKey: enter, context: ClipboardListKeyContext(control: true)), .enter)
        let plain = ClipboardListKeyContext(queryEmpty: false, caretAtEnd: false)
        XCTAssertEqual(ClipboardListKeys.key(virtualKey: ClipboardListKeys.escapeKey, context: plain), .escape)
        XCTAssertEqual(ClipboardListKeys.key(virtualKey: ClipboardListKeys.upKey, context: plain), .up)
        XCTAssertEqual(ClipboardListKeys.key(virtualKey: ClipboardListKeys.downKey, context: plain), .down)
        XCTAssertEqual(ClipboardListKeys.key(virtualKey: ClipboardListKeys.tabKey, context: plain), .nextFilter)
        XCTAssertTrue(ClipboardListKeys.key(virtualKey: ClipboardListKeys.letterP, context: plain) == nil)
        var control = plain
        control.control = true
        XCTAssertEqual(ClipboardListKeys.key(virtualKey: ClipboardListKeys.letterP, context: control), .togglePin)
    }

    /// The window at 96 DPI on a 1920x1080 work area: 720 wide, centred, the search, the kind row and 12 row lines;
    /// at 192 DPI every length doubles; on a short work area it stays inside it.
    func testLayoutScalesAndStaysInsideTheWorkArea() {
        let work = LauncherRect(x: 0, y: 0, width: 1920, height: 1080)
        let layout = ClipboardListLayout.make(workArea: work, dpi: 96)
        XCTAssertEqual(layout.window.width, 720)
        XCTAssertEqual(layout.window.x, 600)
        XCTAssertEqual(layout.rows.count, ClipboardListModel.maxVisibleRows)
        XCTAssertEqual(layout.window.height, 3 * 12 + 14 * 28)
        XCTAssertEqual(layout.filter.y, 12 + 12 + 28)
        let double = ClipboardListLayout.make(workArea: work, dpi: 192)
        XCTAssertEqual(double.window.height, 2 * layout.window.height)
        XCTAssertEqual(double.fontHeight, 2 * layout.fontHeight)
        let short = LauncherRect(x: 100, y: 50, width: 1280, height: 600)
        let fitted = ClipboardListLayout.make(workArea: short, dpi: 120)
        XCTAssertGreaterThanOrEqual(fitted.window.y, short.y)
        XCTAssertLessThanOrEqual(fitted.window.y + fitted.window.height, short.y + short.height)
    }
}
