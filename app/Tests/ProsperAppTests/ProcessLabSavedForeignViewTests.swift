import AppKit
@testable import ProcessMemoryCore
@testable import ProsperApp
import SwiftUI
import XCTest

/// #3455: the sheet for a list of another program, never on screen.
@MainActor
final class ProcessLabSavedForeignViewTests: XCTestCase {
    private typealias Lists = ProcessLabSavedForeignTests

    private func all<V: NSView>(_ kind: V.Type, in view: NSView) -> [V] { ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { all(kind, in: $0) } }

    private func settle(_ window: NSWindow) async {
        for _ in 0..<6 {
            window.contentView?.layoutSubtreeIfNeeded()
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        }
    }

    private func host(_ foreign: ProcessLabForeign) async -> (window: NSWindow, view: NSView, saved: ProcessLabSaved) {
        let saved = ProcessLabSaved(KeptTableModel(locale: Lists.english))
        saved.showForTest(.foreign(foreign))
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessLabSavedSheet(saved: saved) })
        hosting.sizingOptions = []
        let window = NSWindow(contentViewController: hosting)
        (window.isReleasedWhenClosed, window.isExcludedFromWindowsMenu, window.styleMask) = (false, true, [.titled])
        window.setContentSize(ProcessLabSavedSheet.size(.foreign(foreign), scale: ThemeRuntime.scale))
        await settle(window)
        return (window, hosting.view, saved)
    }

    private func key(_ code: UInt16, _ letters: String = "", _ held: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: held, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: letters, charactersIgnoringModifiers: letters, isARepeat: false, keyCode: code))
    }

    func testKeysTickOpenTakeAndCancel() async throws {
        _ = ThemeStore.shared
        let f = Lists.foreign(Lists.list()), (window, view, saved) = await host(f)
        defer { window.close() }
        let table = try XCTUnwrap(all(ProcessLabForeignTable.self, in: view).first)
        XCTAssertEqual(table.numberOfRows, 8)
        XCTAssertTrue(window.makeFirstResponder(table))
        XCTAssertEqual(f.selected, 0)
        table.keyDown(with: try key(49, " "))
        XCTAssertEqual(f.ticks.count, 3)
        XCTAssertTrue(table.performKeyEquivalent(with: try key(0, "a", .command)))
        XCTAssertEqual(f.ticks.count, 8)
        table.keyDown(with: try key(123))
        XCTAssertEqual(table.numberOfRows, 4)
        XCTAssertEqual(table.selectedRow, 0)
        table.keyDown(with: try key(124))
        XCTAssertEqual(table.numberOfRows, 8)
        table.keyDown(with: try key(36, "\r"))
        XCTAssertTrue(f.isTaking)
        table.keyDown(with: try key(53, "\u{1B}"))
        XCTAssertTrue(saved.sheet == nil && saved.work == nil)
    }

    func testEachTickSaysItsRowAndItsState() async throws {
        _ = ThemeStore.shared
        let f = Lists.foreign(Lists.list()), (window, view, _) = await host(f)
        defer { window.close() }
        let cells = { self.all(ProcessLabForeignNameCell.self, in: view).filter { !$0.label.stringValue.isEmpty } }
        let health = try XCTUnwrap(cells().first { $0.label.stringValue == "Health" }), player = try XCTUnwrap(cells().first { $0.label.stringValue == "Player" })
        XCTAssertEqual(health.tick.accessibilityLabel(), "Health, chosen")
        health.onTick?()
        XCTAssertEqual(health.tick.accessibilityLabel(), "Health, not chosen")
        XCTAssertEqual(health.tick.state, .off)
        XCTAssertEqual(player.tick.accessibilityLabel(), "Player, partly chosen")
        XCTAssertEqual(player.tick.state, .mixed)
        XCTAssertEqual(player.branch.accessibilityLabel(), "Close Player")
        XCTAssertGreaterThan(health.label.frame.minX, player.label.frame.minX, "set in by its depth")
        let pane = try XCTUnwrap(all(ProcessLabForeignRowsPane.self, in: view).first)
        XCTAssertEqual(pane.count.stringValue, "7 of 8 chosen")
        XCTAssertEqual(pane.content(1, .address).text, "1000")
        XCTAssertEqual(pane.content(5, .why).text, "Is a script, was not run.")
        XCTAssertEqual(all(ProcessRowView.self, in: view).compactMap { $0.accessibilityLabel() }.first { $0.hasPrefix("Health") }, "Health, not chosen, level 2")
    }

    /// #3495
    func testBitsSayThatTheyAreToBeChecked() async throws {
        _ = ThemeStore.shared
        var list = Lists.list()
        list.rows.insert(Lists.row("Flags", 0, .bits(start: 3, length: 2)), at: 0)
        let (window, view, _) = await host(Lists.foreign(list))
        defer { window.close() }
        let pane = try XCTUnwrap(all(ProcessLabForeignRowsPane.self, in: view).first), words = "Check which bits are meant before you change them."
        XCTAssertEqual(pane.content(0, .why), KeptCellContent(text: words, hint: words))
        XCTAssertEqual(pane.content(0, .kind).text, "2 bits, from bit 3")
        XCTAssertEqual(pane.content(2, .why).text, "", "a whole number")
        XCTAssertTrue(all(KeptCell.self, in: view).contains { $0.label.stringValue == words && !$0.visibleRect.isEmpty }, "in sight")
    }

    /// The text of a script is only text, and macOS is not asked about it.
    func testATextIsOnlyToLookAt() async throws {
        _ = ThemeStore.shared
        let f = Lists.foreign(Lists.list(scripts: [ForeignText(row: nil, title: "Main", text: "see https://example.com\n" + String(repeating: "x", count: 600))]))
        f.part = .texts
        let (window, view, _) = await host(f)
        defer { window.close() }
        let text = try XCTUnwrap(all(ProcessLabForeignTextView.self, in: view).first), table = try XCTUnwrap(all(ProcessLabForeignTable.self, in: view).first)
        await labUntil("the notes are first") { text.string == "Their notes" }
        XCTAssertEqual(table.numberOfRows, 3)
        table.selectRowIndexes([1], byExtendingSelection: false)
        await labUntil("the text is there") { text.string.hasPrefix("see https") }
        XCTAssertNil(text.textStorage?.attribute(.link, at: 6, effectiveRange: nil))
        XCTAssertTrue(!text.isEditable && text.isSelectable && !text.isAutomaticLinkDetectionEnabled && !text.isAutomaticDataDetectionEnabled)
        XCTAssertNil(text.validRequestor(forSendType: .string, returnType: nil))
        XCTAssertEqual(text.menu(for: try key(0))?.items.map(\.title), ["Copy", "Select All"])
        XCTAssertEqual(text.writingToolsBehavior, NSWritingToolsBehavior.none)
        text.selectAll(nil)
        // What the menu bar asks before it offers something; nothing is run here.
        for (action, isOffered) in [(#selector(NSText.copy(_:)), true), (#selector(NSText.selectAll(_:)), true), (#selector(NSTextView.startSpeaking(_:)), false),
                                    (#selector(NSTextView.orderFrontSharingServicePicker(_:)), false), (Selector(("showWritingTools:")), false)] {
            let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
            XCTAssertEqual(text.validateMenuItem(item), isOffered, "\(action)")
            XCTAssertEqual(text.validateUserInterfaceItem(item), isOffered, "\(action)")
        }
        let manager = try XCTUnwrap(text.layoutManager), container = try XCTUnwrap(text.textContainer)
        manager.ensureLayout(for: container)
        XCTAssertGreaterThan(manager.usedRect(for: container).width, 3_000, "a long line does not wrap")
        table.selectRowIndexes([2], byExtendingSelection: false)
        await labUntil("the keys are there") { text.string.hasPrefix("Control + F1\nSet to 100") }
    }

    func testTextsAreThereOnlyWhenTheListHasSome() {
        var list = Lists.list(scripts: [])
        XCTAssertEqual(Lists.foreign(list).parts, [.rows, .texts, .summary])
        list.keys = []
        let f = Lists.foreign(list)
        XCTAssertEqual(f.parts, [.rows, .texts, .summary], "its notes alone are enough")
        XCTAssertTrue(f.textCount == 1 && f.textTitle(0) == ("Notes", "Of the whole list"))
        XCTAssertEqual(ProcessLabForeignWords.text(0, list), "Their notes")
        list.notes = ""
        XCTAssertEqual(Lists.foreign(list).parts, [.rows, .summary])
    }

    func testTheSizeCanBeChangedAndKeepsWithinTheScreen() async throws {
        _ = ThemeStore.shared
        for scale in [0.85, 1, 1.15] {
            let (least, most) = ProcessLabForeignRoom.sizes(room: NSSize(width: 1_260, height: 680), scale: scale), usual = ProcessLabForeignRoom.usual(scale: scale)
            XCTAssertTrue(least.width <= usual.width && least.height <= usual.height && usual.width <= most.width && usual.height <= most.height)
            XCTAssertEqual(most, NSSize(width: 1_260, height: 680))
        }
        let small = ProcessLabForeignRoom.sizes(room: NSSize(width: 400, height: 300), scale: 1)
        XCTAssertEqual(small.least, small.most, "never more than there is")
        let (window, _, _) = await host(Lists.foreign(Lists.list()))
        defer { window.close() }
        XCTAssertTrue(window.styleMask.contains(.resizable))
    }

    /// In the smallest sheet, in each size of the texts, with all that can stand there.
    func testAllFitsInTheSmallestSheet() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [0.85, 1, 1.15] {
            ThemeRuntime.scale = size
            var list = Lists.list(scripts: [ForeignText(row: 5, title: "Big", text: String(repeating: "x", count: KeptFrame.notesLimit)),
                                             ForeignText(row: nil, title: "Main", text: "whole")])
            list.rows += (0..<99_992).map { Lists.row("Row \($0)", at: UInt64($0)) }
            let f = Lists.foreign(list), (window, view, _) = await host(f)
            defer { window.close() }
            f.turn(1)
            f.keepsScripts = true
            f.take(false, problem: "The list can hold 10,000 rows at most.")
            XCTAssertEqual(f.left, 1)
            window.setContentSize(ProcessLabForeignRoom.sizes(room: NSSize(width: 1_260, height: 680), scale: size).least)
            await settle(window)
            let pane = try XCTUnwrap(all(ProcessLabForeignRowsPane.self, in: view).first)
            XCTAssertTrue(pane.clipsToBounds, "it would paint over the heading")
            XCTAssertEqual(pane.count.stringValue, "99,999 of 100,000 chosen")
            XCTAssertGreaterThanOrEqual(pane.field.frame.width, 120 * size)
            XCTAssertLessThan(pane.field.frame.maxX, pane.count.frame.minX)
            XCTAssertLessThan(pane.count.frame.maxX, pane.all.frame.minX)
            XCTAssertLessThan(pane.none.frame.maxX, pane.bounds.width)
            XCTAssertGreaterThan(pane.scroll.frame.height, 80 * size, "some rows are in sight")
            XCTAssertTrue(view.bounds.contains(pane.convert(pane.bounds, to: view)))
        }
    }

    /// For the eye.
    func testLooks() async throws {
        let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"]
        _ = ThemeStore.shared
        let old = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = old.0; NSApp?.appearance = old.1 }
        for isDark in [true, false] {
            NSApplication.shared.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            ThemeRuntime.palette = try isDark ? old.0 : ProcessThreadsPageTests.theme("daylight")
            for part in ProcessLabForeign.Part.allCases {
                let f = Lists.foreign(Lists.list())
                f.part = part
                f.turn(1)
                f.keepsScripts = true
                let (window, view, _) = await host(f)
                defer { window.close() }
                window.appearance = NSApp?.appearance
                if let text = all(ProcessLabForeignTextView.self, in: view).first { await labUntil("the text is there") { !text.string.isEmpty } }
                view.layoutSubtreeIfNeeded()
                let picture = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: picture)
                let png = try XCTUnwrap(picture.representation(using: .png, properties: [:]))
                if let dir { try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("foreign-\(part.rawValue)-\(isDark ? "dark" : "light").png")) }
            }
        }
    }
}
