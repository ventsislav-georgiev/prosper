import ProsperClipboard
import CryptoKit
import os
import SwiftUI
import XCTest
@testable import ProsperApp
@_spi(ProsperApp) import ProsperCore

/// #1000: the clipboard panel says when history is not being saved (ClipboardStore.notice), and Cmd-Delete on the
/// last row selects the row above. Offscreen: every store lives in a tempDir() with an injected key source, the
/// view is hosted in a window that is never shown, and no key event and no pasteboard is touched.
@MainActor
final class ClipboardPanelNoticeTests: XCTestCase {

    private struct NoKey: Error {}

    private func gate(_ key: SymmetricKey, _ open: OSAllocatedUnfairLock<Bool>) -> ClipboardCrypto.KeySource {
        { if open.withLock({ $0 }) { return key }; throw NoKey() }
    }

    private func view(_ store: ClipboardStore, _ model: ClipboardPanelModel = ClipboardPanelModel()) -> ClipboardView {
        ClipboardView(store: store, model: model, onCommit: { _ in }, onCopy: { _ in }, onCancel: {})
    }

    /// The static-text nodes an AX client reads in the hosted panel view.
    private func staticTexts(_ store: ClipboardStore, until done: ([AXTreeNode]) -> Bool) -> [AXTreeNode] {
        AXTreeSupport.tree(Themed { self.view(store) }, CGSize(width: 750, height: 520), until: done)
            .filter { !$0.ignored && $0.role == "AXStaticText" }
    }

    private func reads(_ nodes: [AXTreeNode]) -> Bool { nodes.contains { $0.named(ClipboardStore.keyNotice) } }

    func testNoticeLineShownWhileTheKeyIsMissingAndGoneOnceItReturns() {
        let open = OSAllocatedUnfairLock(initialState: false)
        let store = ClipboardStore(dir: tempDir(), keySource: gate(SymmetricKey(size: .bits256), open))
        XCTAssertTrue(store.notice == nil, "a store with nothing to save says nothing")
        store.addText("alpha")
        XCTAssertEqual(store.notice, ClipboardStore.keyNotice)

        let shown = staticTexts(store) { self.reads($0) }
        XCTAssertTrue(reads(shown), "the notice is static text in the panel while nothing is saved")
        XCTAssertEqual(store.items.count, 1, "the line never replaces the clips held in memory")

        open.withLock { $0 = true }
        store.addText("beta")
        XCTAssertTrue(store.notice == nil, "the key is back and the store saved")
        let gone = AXTreeSupport.tree(Themed { self.view(store) }, CGSize(width: 750, height: 520)) { _ in true }
        XCTAssertFalse(reads(gone), "the line is gone as soon as notice is nil")
        XCTAssertEqual(store.items.count, 2)
    }

    func testNoticeLineTextIsTheStoresNoticeVerbatim() {
        let store = ClipboardStore(dir: tempDir(), keySource: { throw NoKey() })
        store.addText("alpha")
        let shown = staticTexts(store) { self.reads($0) }
        XCTAssertTrue(shown.contains { $0.named(store.notice ?? "") && $0.named(ClipboardStore.keyNotice) },
                      "one static text whose words equal ClipboardStore.keyNotice")
    }

    func testPanelGrowsWhenTheNoticeAppearsAndDisappears() {
        let pixel = AXTreeSupport.devicePixel   // CI backs at 1x (a pixel is 1 pt there, 0.5 pt at 2x): never a literal 0.5
        let open = OSAllocatedUnfairLock(initialState: false)
        let store = ClipboardStore(dir: tempDir(), keySource: gate(SymmetricKey(size: .bits256), open))
        let panel = ClipboardPanel(store: store)   // built, never ordered front
        XCTAssertFalse(panel.panel.isVisible)
        let before = panel.panel.frame.height
        store.addText("alpha")
        pump { panel.panel.frame.height > before }
        XCTAssertGreaterThan(panel.panel.frame.height, before, "the hosting view grows the panel for the notice line")
        open.withLock { $0 = true }
        store.addText("beta")
        pump { panel.panel.frame.height <= before + pixel }
        XCTAssertEqual(panel.panel.frame.height, before, accuracy: pixel, "back to its height once the line is gone")
        XCTAssertFalse(panel.panel.isVisible)
    }

    private func pump(until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !done() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
    }

    /// The view's own delete handler (what Cmd-Delete calls), no key event.
    func testDeleteSelectedOnTheLastRowSelectsTheRowAbove() throws {
        let store = ClipboardStore(dir: tempDir(), keySource: { SymmetricKey(size: .bits256) })
        for t in ["one", "two", "three"] { store.addText(t) }
        let rows = store.historyRows.map(\.id)
        XCTAssertEqual(rows.count, 3)
        let model = ClipboardPanelModel()
        model.selectedId = rows.last
        view(store, model).deleteSelected()
        XCTAssertEqual(store.historyRows.map(\.id), Array(rows.prefix(2)), "the last row is gone")
        XCTAssertEqual(model.selectedId, rows[1], "the row above, not the first row")
    }

    /// #2570: the view lists ProsperCore's filter of the store's rows under the model's query: deleting the
    /// selected match selects the next MATCH, skipping the row the query hides.
    func testDeleteUnderAQuerySelectsTheNextMatch() throws {
        let store = ClipboardStore(dir: tempDir(), keySource: { SymmetricKey(size: .bits256) })
        for t in ["alpha one", "beta two", "alpha three"] { store.addText(t) }
        let rows = store.historyRows
        XCTAssertEqual(rows.map(\.preview), ["alpha three", "beta two", "alpha one"])
        let model = ClipboardPanelModel()
        model.query = "  ALPHA "
        model.selectedId = rows.first?.id
        view(store, model).deleteSelected()
        XCTAssertEqual(model.selectedId, rows.last?.id, "the next match, not the hidden beta row")
    }

    /// #2570: the view lists ProsperCore's kind filter under the model's type filter: deleting the selected text row
    /// selects the next TEXT row, skipping the link.
    func testDeleteUnderAKindFilterSelectsTheNextRowOfTheKind() throws {
        let store = ClipboardStore(dir: tempDir(), keySource: { SymmetricKey(size: .bits256) })
        for t in ["a note", "https://example.com/page", "a memo"] { store.addText(t) }
        let rows = store.historyRows
        XCTAssertEqual(rows.map(\.kind), [.text, .link, .text])
        let model = ClipboardPanelModel()
        model.typeFilter = .text
        model.selectedId = rows.first?.id
        view(store, model).deleteSelected()
        XCTAssertEqual(model.selectedId, rows.last?.id, "the next text row, not the link")
    }

    /// #2570: a row copied now is listed under Today (the panel passes the clock's now to the core's sections), and
    /// the sections hold the filtered rows. The view is built, never hosted or shown.
    func testARowCopiedNowIsListedUnderToday() {
        let store = ClipboardStore(dir: tempDir(), keySource: { SymmetricKey(size: .bits256) })
        store.addText("fresh row")
        store.addText("other row")
        let model = ClipboardPanelModel()
        XCTAssertEqual(view(store, model).sectioned.map(\.section), [.today])
        XCTAssertEqual(view(store, model).sectioned.first?.items.count, 2)
        model.query = "fresh"
        XCTAssertEqual(view(store, model).sectioned.flatMap(\.items).map(\.preview), ["fresh row"], "the filtered rows")
    }
}
