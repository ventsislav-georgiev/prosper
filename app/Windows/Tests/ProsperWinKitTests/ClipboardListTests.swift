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
        /// #2605: hold each copy's completion (an image row converting off the main queue) until `answer`.
        var holdCopies = false
        private(set) var held: [ClipboardCopyRequest] = []
        var heldCount: Int { held.count }
        /// #2607: every request the session made, in order (answered ones too), to ask their still-wanted check.
        private(set) var requests: [ClipboardCopyRequest] = []

        func copy(_ item: ClipboardItem, _ request: ClipboardCopyRequest) {
            events.append("copy \(item.preview)")
            requests.append(request)
            if holdCopies { held.append(request) } else { request(copyResult) }
        }

        /// Answers the oldest held copy with `copied`.
        func answer(_ copied: Bool) {
            guard !held.isEmpty else { return XCTFail("no copy is held") }
            let completion = held.removeFirst()
            events.append("answer \(copied)")
            completion(copied)
        }
    }

    private func makeSession(_ store: FakeStore, foreground: Int = 0x1234,
                         harness: Harness) -> (ClipboardListSession, ClipboardPasteRecorder) {
        let recorder = ClipboardPasteRecorder(foreground: foreground)
        recorder.log = { harness.events.append($0) }
        let session = ClipboardListSession(model: model(store), system: recorder) { harness.copy($0, $1) }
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
        XCTAssertEqual(harness.events, ["foreground", "copy second", "hide", "restore \(0x1234)", "facts \(0x1234)",
                                        "focus \(0x1234)", "send 4"])
        XCTAssertEqual(recorder.pauses, [], "a target whose focus is ready at once is not waited for")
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

    /// #2600 (QA q1589 n2): an elevated target (or one whose token did not answer) is restored but gets no Ctrl+V
    /// (UIPI would drop it while SendInput still counted it in): copied only, reported. With Prosper itself elevated
    /// the same target is pasted into.
    func testElevatedTargetIsRestoredButCopiedOnly() {
        let unanswered = ProcessFactsCache.Facts(opened: true, exe: "example.exe", elevated: nil)
        let elevated = ProcessFactsCache.Facts(opened: true, exe: "example.exe", elevated: true)
        for facts in [elevated, unanswered] {
            let store = FakeStore([row("only")])
            let harness = Harness()
            let (session, recorder) = makeSession(store, harness: harness)
            recorder.targetFacts = facts
            session.willShow()
            let item = store.items.first ?? row("missing")
            XCTAssertEqual(session.copyAndPaste(item), .copiedOnly, "\(facts)")
            XCTAssertEqual(harness.events, ["foreground", "copy only", "hide", "restore \(0x1234)", "facts \(0x1234)"],
                           "\(facts)")
            XCTAssertEqual(recorder.batches.count, 0, "\(facts)")
            XCTAssertEqual(harness.reports.count, 1, "\(facts)")
            XCTAssertTrue(harness.reports.first?.contains("elevated") == true, "\(facts)")
        }
        let store = FakeStore([row("only")])
        let harness = Harness()
        let (session, recorder) = makeSession(store, harness: harness)
        recorder.targetFacts = elevated
        recorder.ownElevated = true
        session.willShow()
        XCTAssertEqual(session.copyAndPaste(store.items.first ?? row("missing")), .pasted)
        XCTAssertEqual(recorder.batches.count, 1, "an elevated Prosper pastes into an elevated window")
    }

    /// #2600 (QA q1589 n2): when UIPI blocks the paste: an elevated target, an unanswered token, a process that did
    /// not open; never when Prosper is elevated or the window has no process; a plain target is pasted into.
    func testUipiBlocksTable() {
        typealias Facts = ProcessFactsCache.Facts
        let plain = Facts(opened: true, exe: "example.exe", elevated: false)
        let elevated = Facts(opened: true, exe: "example.exe", elevated: true)
        let unanswered = Facts(opened: true, exe: "example.exe", elevated: nil)
        let unopened = Facts(opened: false, exe: nil, elevated: nil)
        XCTAssertFalse(ClipboardListSession.uipiBlocks(target: plain, ownElevated: false))
        XCTAssertTrue(ClipboardListSession.uipiBlocks(target: elevated, ownElevated: false))
        XCTAssertTrue(ClipboardListSession.uipiBlocks(target: unanswered, ownElevated: false))
        XCTAssertTrue(ClipboardListSession.uipiBlocks(target: unopened, ownElevated: false))
        XCTAssertFalse(ClipboardListSession.uipiBlocks(target: nil, ownElevated: false))
        for facts in [plain, elevated, unanswered, unopened] {
            XCTAssertFalse(ClipboardListSession.uipiBlocks(target: facts, ownElevated: true), "\(facts)")
        }
    }

    /// #2600 (QA q1589 n3): a target that takes its focus late is probed every 5 ms until it has it, then pasted into,
    /// with nothing reported.
    func testPasteWaitsForTheTargetsFocus() {
        let store = FakeStore([row("only")])
        let harness = Harness()
        let (session, recorder) = makeSession(store, harness: harness)
        recorder.focusLateProbes = 3
        session.willShow()
        XCTAssertEqual(session.copyAndPaste(store.items.first ?? row("missing")), .pasted)
        XCTAssertEqual(recorder.pauses, [5, 5, 5])
        XCTAssertEqual(harness.events.filter { $0.hasPrefix("focus") }.count, 4)
        XCTAssertEqual(harness.events.last, "send 4", "Ctrl+V after the focus was seen")
        XCTAssertEqual(harness.reports, [])
    }

    /// #2600 (QA q1589 n3): a target whose focus never shows is waited for 50 ms in all, then Ctrl+V is sent anyway,
    /// reported.
    func testFocusNeverSeenIsWaitedFiftyMillisecondsThenSent() {
        let store = FakeStore([row("only")])
        let harness = Harness()
        let (session, recorder) = makeSession(store, harness: harness)
        recorder.focusLateProbes = nil
        session.willShow()
        XCTAssertEqual(session.copyAndPaste(store.items.first ?? row("missing")), .pasted)
        XCTAssertEqual(recorder.pauses.reduce(0, +), ClipboardListSession.focusWaitMilliseconds)
        XCTAssertEqual(recorder.pauses.count, 10)
        XCTAssertEqual(recorder.batches.count, 1)
        XCTAssertEqual(harness.reports.count, 1)
        XCTAssertTrue(harness.reports.first?.contains("50 ms") == true)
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

    /// #2605: a copy that answers later (an image row's DIB converted off the main queue) holds the hide and the paste
    /// until its completion; a second Enter meanwhile is ignored (no second copy, the action `.none`); the success
    /// then hides, restores and pastes, moves the row to the top and tells the outcome.
    func testHeldCopyPastesOnlyWhenItAnswersAndASecondEnterIsIgnored() {
        let store = FakeStore([row("image row")])
        let harness = Harness()
        harness.holdCopies = true
        let (session, recorder) = makeSession(store, harness: harness)
        var outcomes: [ClipboardPasteOutcome] = []
        session.onOutcome = { outcomes.append($0) }
        session.willShow()
        let item = store.items.first ?? row("missing")
        XCTAssertEqual(session.key(.enter), .copyAndPaste(item))
        XCTAssertEqual(harness.events, ["foreground", "copy image row"], "hidden or pasted before the copy answered")
        XCTAssertTrue(session.copyPending)
        XCTAssertTrue(session.lastOutcome == nil)
        XCTAssertEqual(session.key(.enter), ClipboardListAction.none, "a second Enter while the copy runs")
        XCTAssertEqual(harness.heldCount, 1, "a second copy was started")
        XCTAssertEqual(store.pastedCalls, [], "moved to the top before the copy answered")
        harness.answer(true)
        XCTAssertEqual(harness.events, ["foreground", "copy image row", "answer true", "hide", "restore \(0x1234)",
                                        "facts \(0x1234)", "focus \(0x1234)", "send 4"])
        XCTAssertEqual(recorder.batches.count, 1)
        XCTAssertEqual(session.lastOutcome, .pasted)
        XCTAssertEqual(outcomes, [.pasted])
        XCTAssertFalse(session.copyPending)
        XCTAssertEqual(store.pastedCalls, [item.id])
        XCTAssertEqual(harness.reports, [])
    }

    /// #2605: `copyAndPaste` itself (not only the key) starts no second copy while this show's copy runs: nil, nothing.
    func testCopyAndPasteWhilePendingStartsNothing() {
        let store = FakeStore([row("image row")])
        let harness = Harness()
        harness.holdCopies = true
        let (session, _) = makeSession(store, harness: harness)
        session.willShow()
        let item = store.items.first ?? row("missing")
        XCTAssertTrue(session.copyAndPaste(item) == nil, "an outcome before the copy answered")
        XCTAssertTrue(session.copyAndPaste(item) == nil)
        XCTAssertEqual(harness.heldCount, 1, "a second copy was started while the first ran")
        harness.answer(true)
        XCTAssertEqual(session.lastOutcome, .pasted)
    }

    /// #2605: a held copy that answers false (the PNG did not convert; #2606 a clipboard that moved meanwhile) is
    /// reported with the list left open and nothing pasted or moved; Enter works again after it.
    func testHeldCopyThatFailsReportsAndEnterWorksAgain() {
        let store = FakeStore([row("image row")])
        let harness = Harness()
        harness.holdCopies = true
        let (session, recorder) = makeSession(store, harness: harness)
        session.willShow()
        session.key(.enter)
        harness.answer(false)
        XCTAssertEqual(harness.events, ["foreground", "copy image row", "answer false"], "hidden after a failed copy")
        XCTAssertEqual(session.lastOutcome, .copyFailed)
        XCTAssertEqual(recorder.batches.count, 0)
        XCTAssertEqual(store.pastedCalls, [])
        XCTAssertEqual(harness.reports.count, 1)
        XCTAssertTrue(harness.reports.first?.contains("failed") == true)
        XCTAssertTrue(session.pasteTarget == 0x1234, "still open, the target is kept")
        XCTAssertFalse(session.copyPending)
        session.key(.enter)
        XCTAssertEqual(harness.heldCount, 1, "Enter after the failure did not copy again")
    }

    /// #2605: the list hidden (Esc, lost focus) before the held copy answered: the row is on the clipboard (moved to
    /// the top) but nothing is restored or pasted, reported; no second hide.
    func testCopyAnsweringAfterTheListHidPastesNothing() {
        let store = FakeStore([row("image row")])
        let harness = Harness()
        harness.holdCopies = true
        let (session, recorder) = makeSession(store, harness: harness)
        session.willShow()
        let item = store.items.first ?? row("missing")
        session.key(.enter)
        session.didHide()
        harness.answer(true)
        XCTAssertEqual(session.lastOutcome, .copiedOnly)
        XCTAssertEqual(harness.events, ["foreground", "copy image row", "answer true"])
        XCTAssertEqual(recorder.batches.count, 0)
        XCTAssertEqual(store.pastedCalls, [item.id], "the copied row did not move to the top")
        XCTAssertEqual(harness.reports.count, 1)
        XCTAssertTrue(harness.reports.first?.contains("closed") == true)
    }

    /// #2605: the list shown again (over another window) before the first show's held copy answered: Enter works in
    /// the new show; the old copy's answer pastes nothing, the new one pastes into the new show's window.
    func testCopyFromAnEarlierShowDoesNotPasteIntoTheNewShow() {
        let store = FakeStore([row("image row")])
        let harness = Harness()
        harness.holdCopies = true
        let (session, recorder) = makeSession(store, harness: harness)
        session.willShow()
        session.key(.enter)
        recorder.foreground = 0x5678
        session.willShow()
        XCTAssertFalse(session.copyPending, "the old show's copy blocked Enter in the new show")
        session.key(.enter)
        XCTAssertEqual(harness.heldCount, 2)
        harness.answer(true)
        XCTAssertEqual(session.lastOutcome, .copiedOnly, "the old show's copy pasted")
        XCTAssertEqual(recorder.batches.count, 0)
        XCTAssertTrue(session.copyPending, "the old copy's answer cleared the new show's pending copy")
        harness.answer(true)
        XCTAssertEqual(session.lastOutcome, .pasted)
        XCTAssertEqual(recorder.restored, [0x5678])
        XCTAssertEqual(recorder.batches.count, 1)
    }

    /// #2607: a failed copy with the list open puts the failure on the status line (told through `onStatusChange`);
    /// the next key empties it, and so does the next show. A key that fails again sets it again.
    func testFailedCopySetsTheStatusAndTheNextKeyClearsIt() {
        let store = FakeStore([row("first"), row("second", minutesAgo: 2)])
        let harness = Harness()
        harness.copyResult = false
        let (session, _) = makeSession(store, harness: harness)
        var told = 0
        session.onStatusChange = { told += 1 }
        session.willShow()
        XCTAssertTrue(session.status == nil)
        XCTAssertEqual(told, 0, "an unchanged empty status was told")
        session.key(.enter)
        XCTAssertEqual(session.lastOutcome, .copyFailed)
        XCTAssertEqual(session.status, ClipboardListSession.copyFailedStatus)
        XCTAssertEqual(told, 1)
        session.key(.down)
        XCTAssertTrue(session.status == nil, "the next key left the failure on screen")
        XCTAssertEqual(told, 2)
        session.key(.enter)
        XCTAssertEqual(session.status, ClipboardListSession.copyFailedStatus, "a second failure did not show")
        session.willShow()
        XCTAssertTrue(session.status == nil, "the next show kept the old failure")
        session.key(.enter)
        session.clearStatus()
        XCTAssertTrue(session.status == nil, "clearStatus (the window's typed key) kept the failure")
    }

    /// #2607: a held copy that fails with the list still open shows on the status line; one that fails after the list
    /// was closed (#2607 n1: the listener skipped the write) is reported as nothing copied and shows nothing.
    func testHeldCopyFailingAfterTheListClosedSetsNoStatus() {
        let store = FakeStore([row("image row")])
        let harness = Harness()
        harness.holdCopies = true
        let (session, _) = makeSession(store, harness: harness)
        session.willShow()
        session.key(.enter)
        harness.answer(false)
        XCTAssertEqual(session.status, ClipboardListSession.copyFailedStatus, "a failure in the open list")
        session.willShow()
        session.key(.enter)
        session.didHide()
        harness.answer(false)
        XCTAssertEqual(session.lastOutcome, .copyFailed)
        XCTAssertTrue(session.status == nil, "a closed list's skipped copy showed a failure")
        XCTAssertTrue(harness.reports.last?.contains("nothing copied") == true, "\(harness.reports)")
    }

    /// #2607 (QA q1601 n1): the copy's still-wanted check holds while its show lasts and ends with it: at `didHide`
    /// (Esc, lost focus) and at the next show, so the listener writes no image row the user closed the list on.
    func testCopyIsStillWantedOnlyWhileItsShowLasts() {
        let store = FakeStore([row("image row")])
        let harness = Harness()
        harness.holdCopies = true
        let (session, _) = makeSession(store, harness: harness)
        session.willShow()
        session.key(.enter)
        XCTAssertEqual(harness.requests.last?.stillWanted(), true, "not wanted in its own show")
        session.didHide()
        XCTAssertEqual(harness.requests.last?.stillWanted(), false, "still wanted after the list hid")

        session.willShow()
        session.key(.enter)
        XCTAssertEqual(harness.requests.count, 2)
        XCTAssertEqual(harness.requests.last?.stillWanted(), true)
        session.willShow()
        XCTAssertEqual(harness.requests.last?.stillWanted(), false, "still wanted in the next show")
        XCTAssertEqual(harness.requests.first?.stillWanted(), false)
    }

    /// #2607 (QA q1601 n2): only Enter waits for a pending copy. Delete of the row being copied removes it at once (the
    /// copy's own blob read then fails: a harmless copyFailed, shown on the status line), and Enter works again.
    func testDeleteWhileACopyIsPendingRemovesTheRow() {
        let store = FakeStore([row("image row"), row("text row", minutesAgo: 2)])
        let harness = Harness()
        harness.holdCopies = true
        let (session, _) = makeSession(store, harness: harness)
        session.willShow()
        let item = session.model.selectedItem ?? row("missing")
        XCTAssertEqual(session.key(.enter), .copyAndPaste(item))
        XCTAssertTrue(session.copyPending)
        XCTAssertEqual(session.key(.delete), .deleted(item), "Delete was blocked while the copy ran")
        XCTAssertEqual(store.deleteCalls, [item.id])
        XCTAssertFalse(session.model.rows.contains { $0.id == item.id })
        XCTAssertTrue(session.copyPending, "the delete ended the pending copy")
        harness.answer(false)
        XCTAssertEqual(session.lastOutcome, .copyFailed)
        XCTAssertEqual(store.pastedCalls, [])
        XCTAssertEqual(session.status, ClipboardListSession.copyFailedStatus)
        XCTAssertFalse(session.copyPending)
        XCTAssertEqual(session.key(.enter), .copyAndPaste(session.model.selectedItem ?? row("missing")))
        XCTAssertEqual(harness.heldCount, 1, "Enter after the failed copy did not copy the next row")
    }

    /// #2605 (QA q1598 n1): the focus wait is 50 ms of wall clock: with each Sleep(5) taking 15.6 ms (Windows' default
    /// timer resolution) it pauses 4 times, not 10 (the old count of the milliseconds asked held about 160 ms).
    func testFocusWaitIsAWallClockDeadline() {
        let store = FakeStore([row("only")])
        let harness = Harness()
        let (session, recorder) = makeSession(store, harness: harness)
        recorder.focusLateProbes = nil
        recorder.pauseNanoseconds = 15_600_000
        session.willShow()
        XCTAssertEqual(session.copyAndPaste(store.items.first ?? row("missing")), .pasted)
        XCTAssertEqual(recorder.pauses.count, 4)
        XCTAssertEqual(recorder.batches.count, 1)
        XCTAssertEqual(harness.reports.count, 1)
    }

    /// #2605: a clock that never moves still ends the wait, after `focusWaitMilliseconds / focusPollMilliseconds`
    /// pauses (the focus would show only at the 101st probe).
    func testFocusWaitEndsWithAFrozenClock() {
        let store = FakeStore([row("only")])
        let harness = Harness()
        let (session, recorder) = makeSession(store, harness: harness)
        recorder.focusLateProbes = 100
        recorder.pauseNanoseconds = 0
        session.willShow()
        XCTAssertEqual(session.copyAndPaste(store.items.first ?? row("missing")), .pasted)
        XCTAssertEqual(recorder.pauses.count, 10)
        XCTAssertEqual(harness.reports.count, 1, "the wait ended without the focus: reported")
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

    /// #2600 (QA q1589 n6): with no row selected, or a selection no longer listed, Down (and Up) select the first row,
    /// not the second.
    func testNilSelectionDownSelectsTheFirstRow() {
        let store = FakeStore([row("first"), row("second", minutesAgo: 2), row("third", minutesAgo: 3)])
        let list = model(store)
        for stale in [nil, Foundation.UUID()] as [Foundation.UUID?] {
            for delta in [1, -1] {
                list.selection = stale
                list.moveSelection(by: delta)
                XCTAssertEqual(list.selectedIndex, 0, "selection \(String(describing: stale)), delta \(delta)")
            }
        }
        var changes = 0
        list.onChange = { changes += 1 }
        list.moveSelection(by: -1)
        XCTAssertEqual(changes, 0, "Up on the first row changes nothing")
        list.moveSelection(by: 1)
        XCTAssertEqual(list.selectedIndex, 1, "a selected row still moves by one")
        XCTAssertEqual(changes, 1)
    }

    /// #2600 (QA q1589 n4): a store change while the list is shown (a capture, a trim) is read on the next refresh
    /// check: the rows redraw and the selected row stays selected; with no change nothing is redrawn.
    func testStoreChangeWhileShownRefreshesTheRows() {
        let store = FakeStore([row("first"), row("second", minutesAgo: 2)])
        let list = model(store)
        list.moveSelection(by: 1)
        var changes = 0
        list.onChange = { changes += 1 }
        XCTAssertFalse(list.refreshIfStoreChanged(), "nothing changed")
        XCTAssertEqual(changes, 0)
        store.items.insert(row("captured", minutesAgo: 0), at: 0)
        XCTAssertTrue(list.refreshIfStoreChanged())
        XCTAssertEqual(list.rows.map(\.preview), ["captured", "first", "second"])
        XCTAssertEqual(list.selectedItem?.preview, "second", "the selection follows its row")
        XCTAssertEqual(changes, 1)
        XCTAssertFalse(list.refreshIfStoreChanged(), "read once per change")
        store.items[0].pinned = true
        XCTAssertTrue(list.refreshIfStoreChanged(), "a pin made elsewhere is a change too")
        store.items[1].title = "renamed"
        XCTAssertTrue(list.refreshIfStoreChanged(), "a rename made elsewhere")
        store.items[1].createdAt = Self.now
        XCTAssertTrue(list.refreshIfStoreChanged(), "a row moved to now (a copy of the same text again)")
        store.items.removeLast()
        XCTAssertTrue(list.refreshIfStoreChanged(), "the last row trimmed")
        XCTAssertEqual(list.rows.count, 2)
        XCTAssertFalse(list.refreshIfStoreChanged())
    }

    /// #2600 (QA q1589 n4): Enter on a row the store dropped since the last read (trimmed at its cap) copies nothing:
    /// the rows are read again and the selection moves; the next Enter copies the row now shown selected. A change
    /// that keeps the selected row does not stop Enter.
    func testEnterOnATrimmedRowRefreshesInsteadOfCopying() {
        let store = FakeStore([row("first"), row("second", minutesAgo: 2), row("third", minutesAgo: 3)])
        let harness = Harness()
        let (session, recorder) = makeSession(store, harness: harness)
        session.willShow()
        session.key(.down)
        let second = session.model.selectedItem ?? row("missing")
        store.items.removeAll { $0.id == second.id }
        XCTAssertEqual(session.key(.enter), ClipboardListAction.none, "a trimmed row was copied")
        XCTAssertEqual(harness.events, ["foreground"], "no copy, no hide")
        XCTAssertEqual(session.model.rows.map(\.preview), ["first", "third"])
        XCTAssertEqual(session.model.selectedItem?.preview, "third")
        store.items.insert(row("captured", minutesAgo: 0), at: 0)
        let third = store.items.last ?? row("missing")
        XCTAssertEqual(session.key(.enter), .copyAndPaste(third), "a change that kept the selected row")
        XCTAssertEqual(recorder.batches.count, 1)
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
        let session = ClipboardListSession(model: list, system: ClipboardPasteRecorder(foreground: 0x1234)) { $1(true) }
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

    /// The window at 96 DPI on a 1920x1080 work area: 720 wide, centred, the search, the kind row, 12 row lines and
    /// (#2607) the status line under the last row, the footer; at 192 DPI every length doubles; on a short work area
    /// it stays inside it.
    func testLayoutScalesAndStaysInsideTheWorkArea() {
        let work = LauncherRect(x: 0, y: 0, width: 1920, height: 1080)
        let layout = ClipboardListLayout.make(workArea: work, dpi: 96)
        XCTAssertEqual(layout.window.width, 720)
        XCTAssertEqual(layout.window.x, 600)
        XCTAssertEqual(layout.rows.count, ClipboardListModel.maxVisibleRows)
        XCTAssertEqual(layout.window.height, 3 * 12 + 15 * 28)
        XCTAssertEqual(layout.filter.y, 12 + 12 + 28)
        XCTAssertEqual(layout.status.y, (layout.rows.last?.y ?? 0) + 28, "the status line is not under the last row")
        XCTAssertEqual(layout.status.y + layout.status.height, layout.window.height - 12, "not the footer")
        XCTAssertEqual(layout.status.x, 12)
        XCTAssertEqual(layout.status.width, 720 - 2 * 12)
        let double = ClipboardListLayout.make(workArea: work, dpi: 192)
        XCTAssertEqual(double.window.height, 2 * layout.window.height)
        XCTAssertEqual(double.fontHeight, 2 * layout.fontHeight)
        let short = LauncherRect(x: 100, y: 50, width: 1280, height: 600)
        let fitted = ClipboardListLayout.make(workArea: short, dpi: 120)
        XCTAssertGreaterThanOrEqual(fitted.window.y, short.y)
        XCTAssertLessThanOrEqual(fitted.window.y + fitted.window.height, short.y + short.height)
    }
}
