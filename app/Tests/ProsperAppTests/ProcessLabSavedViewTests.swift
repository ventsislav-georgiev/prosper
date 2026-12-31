import AppKit
@testable import ProcessMemoryCore
@testable import ProsperApp
import SwiftUI
import XCTest

/// #3444: the window of Process Lab with its list as a file, and the sheets, never on screen.
@MainActor
final class ProcessLabSavedViewTests: XCTestCase {
    private struct Stage { let session: LabSessionRig, model: ProcessLabModel, lab: ProcessLabWindow, window: NSWindow, said: LabSavedRig.Said }

    private func stage() async throws -> Stage {
        _ = ThemeStore.shared
        let session = LabSessionRig(), said = LabSavedRig.Said()
        var hands = ProcessLabSavedHands()
        hands.ask = { _, question, answer in
            said.questions.append(question)
            if !said.answers.isEmpty { answer(said.answers.removeFirst()) }
        }
        let model = ProcessLabModel(session: session.session, picker: LabRig().picker, kept: KeptTableModel(locale: Locale(identifier: "en_US")),
                                    icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil }, saved: hands)
        let lab = ProcessLabWindow { model }
        (lab.present, lab.rememberFrame, lab.isCovered) = ({ _ in }, { _ in }, { _ in false })
        (lab.begin, lab.end, lab.quitting) = ({ _, _ in said.sheets += 1 }, { _, _ in said.sheets -= 1 }, NotificationCenter())
        lab.show()
        addTeardownBlock { @MainActor in lab.close() }
        return Stage(session: session, model: model, lab: lab, window: try XCTUnwrap(lab.window), said: said)
    }

    func testTheWindowShowsTheFileAndAsksBeforeItCloses() async throws {
        let s = try await stage(), window = try XCTUnwrap(s.window as? ProcessLabNSWindow), url = tempDir().appendingPathComponent("a.prosperlab")
        XCTAssertEqual(window.title, "Process Lab")
        try SavedListFile.write(KeptFile(KeptList()), to: url)
        s.model.saved.open(url)
        for _ in 0..<6_000 where s.model.saved.work != nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(window.title, "a.prosperlab \u{2013} Process Lab")
        XCTAssertFalse(window.isDocumentEdited)
        XCTAssertTrue(window.windowShouldClose(window))
        s.model.kept.add([LabSavedRig.row("Health")])
        XCTAssertTrue(window.isDocumentEdited)
        s.said.answers = [.cancel]
        XCTAssertFalse(window.windowShouldClose(window))
        XCTAssertNotNil(s.lab.window, "Cancel leaves it open")
        s.said.answers = [.dontSave]
        XCTAssertFalse(window.windowShouldClose(window))
        XCTAssertNil(s.lab.window, "it closes by itself after the answer")
    }

    func testAnotherProgramAsksFirst() async throws {
        let s = try await stage(), other = LabSessionRig.program(8, "/opt/example/other", bundleID: nil, name: "other")
        s.model.kept.add([LabSavedRig.row("Health")])
        s.model.picker.onPick(LabSessionRig.program(7))
        XCTAssertEqual(s.said.questions, [], "the first program takes nothing away")
        await s.session.say(.opened)
        s.said.answers = [.cancel, .dontSave]
        s.model.picker.onPick(other)
        XCTAssertEqual(s.said.questions, [.changes(.program)])
        XCTAssertEqual(s.model.session.program?.name, "Shop")
        s.model.picker.onPick(other)
        XCTAssertEqual(s.model.session.program?.name, "other")
        XCTAssertEqual(s.model.kept.list.count, 1, "the rows stay")
        XCTAssertTrue(s.model.saved.isEdited)
    }

    /// A question that comes while another sheet is on waits for it.
    func testASheetWaitsForTheOneBefore() async throws {
        let s = try await stage()
        s.model.open(.picker)
        XCTAssertEqual(s.said.sheets, 1)
        s.model.saved.editNotes()
        XCTAssertTrue(s.model.sheet == .picker && s.said.sheets == 1)
        s.model.close(.picker)
        XCTAssertTrue(s.model.sheet == .saved && s.said.sheets == 1)
        s.model.saved.closeSheet()
        XCTAssertTrue(s.model.sheet == nil && s.said.sheets == 0)
        s.model.open(.picker)
        s.model.saved.editNotes()
        s.lab.close()
        XCTAssertTrue(s.model.sheet == nil && s.said.sheets == 0, "none comes to a window that goes")
    }

    func testOneFileCanBeDropped() throws {
        let board = NSPasteboard(name: NSPasteboard.Name("eu.illegible.prosper.xctest.labsaved.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let a = URL(fileURLWithPath: "/Users/example/a.prosperlab") as NSURL, b = URL(fileURLWithPath: "/Users/example/b.prosperlab") as NSURL
        for (items, file) in [([a], a as URL), ([a, b], nil), ([NSURL(string: "https://example.com/a")].compactMap { $0 }, nil)] as [([NSURL], URL?)] {
            board.clearContents()
            board.writeObjects(items)
            XCTAssertEqual(KeptTableController.file(board), file)
        }
    }

    /// The menu beside the filter, with the most that stands at the right of it, in the smallest window.
    func testTheMenuFitsBesideTheFilter() {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [0.85, 1, 1.15] {
            ThemeRuntime.scale = size
            let kept = KeptTableModel(locale: Locale(identifier: "en_US")), saved = ProcessLabSaved(kept), pane = KeptTablePane(model: kept)
            pane.files = NSHostingView(rootView: ProcessLabSavedMenu(saved: saved))
            pane.frame = NSRect(x: 0, y: 0, width: ProcessLabView.smallestSize(scale: size).width, height: 200)
            pane.held.stringValue = "10,000 held"
            (pane.held.isHidden, pane.letAllGo.isHidden) = (false, false)
            pane.needsLayout = true
            pane.layoutSubtreeIfNeeded()
            guard let menu = pane.files else { return XCTFail("no menu") }
            XCTAssertGreaterThan(menu.frame.width, 20)
            XCTAssertLessThan(menu.frame.maxX, pane.field.frame.minX)
            XCTAssertGreaterThanOrEqual(pane.field.frame.width, 150 * size)
            XCTAssertLessThan(pane.field.frame.maxX, pane.held.frame.minX)
        }
    }

    // MARK: the sheets

    private func sheets() throws -> [(name: String, sheet: ProcessLabSaved.Sheet, notes: String)] {
        var mine = KeptList(), theirs = KeptList()
        try mine.add([LabSavedRig.row("Health"), LabSavedRig.row("Gold", 0x2000)])
        try theirs.add([LabSavedRig.row("Life"), LabSavedRig.row("Gold", 0x2000), LabSavedRig.row("Speed", 0x3000)])
        try theirs.setNotes("Theirs")
        let plan = try mine.merged(with: KeptFile(theirs)), foreign = try ForeignList(reading: Array(ProcessMemoryForeignListXMLTests.sample.utf8))
        func names(_ all: [(String, String)]) -> OwnNamesPart {
            OwnNamesPart(reading: all.map { .object(["name": .text($0.0), "place": .text("program+\($0.1)"), "build": .text("0F1E2D3C-0000-4000-8000-000000000001")]) })
        }
        let own = try OwnNames(names([("gold", "10"), ("door", "20"), ("coins", "30")])), more = names([("gold", "18"), ("door", "28"), ("coins", "30"), ("health", "40")])
        let both = ProcessLabSaved.Adding(plan: plan, name: "a list with a rather long name of its own.prosperlab", names: more, own: try own.merged(with: more))
        return [("adding", .adding(.init(plan: plan, name: "a list with a rather long name of its own.prosperlab", names: OwnNamesPart())), ""),
                ("adding-names", .adding(both), ""),
                ("foreign", .foreign(ProcessLabForeign(ProcessLabForeignRows(foreign), lines: ForeignListWords.lines(foreign.summary, locale: Locale(identifier: "en_US")), problem: nil,
                                                       name: "table", url: URL(fileURLWithPath: "/Users/example/table"), isAdding: false, mine: 0, locale: Locale(identifier: "en_US"))), ""),
                ("notes", .notes, "Health is at the start.\nsee https://example.com")]
    }

    private func host(_ sheet: ProcessLabSaved.Sheet, _ notes: String) async throws -> (window: NSWindow, view: NSView) {
        let kept = KeptTableModel(locale: Locale(identifier: "en_US")), saved = ProcessLabSaved(kept)
        XCTAssertTrue(kept.setNotes(notes))
        saved.showForTest(sheet)
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessLabSavedSheet(saved: saved) })
        hosting.sizingOptions = []
        let window = NSWindow(contentViewController: hosting)
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.setContentSize(ProcessLabSavedSheet.size(sheet, scale: ThemeRuntime.scale))
        for _ in 0..<6 {
            window.contentView?.layoutSubtreeIfNeeded()
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        }
        return (window, hosting.view)
    }

    /// What each sheet has to say needs no more room than it has.
    func testEachSheetHasRoom() async throws {
        _ = ThemeStore.shared
        for (name, sheet, notes) in try sheets() {
            let saved = ProcessLabSaved(KeptTableModel(locale: Locale(identifier: "en_US")))
            saved.showForTest(sheet)
            let size = ProcessLabSavedSheet.size(sheet, scale: ThemeRuntime.scale)
            let wanted = NSHostingController(rootView: ProcessLabSavedSheet(saved: saved)).sizeThatFits(in: NSSize(width: size.width, height: 10))
            XCTAssertLessThanOrEqual(wanted.height, size.height, name)
            let (window, view) = try await host(sheet, notes)
            XCTAssertEqual(view.bounds.size, size, name)
            window.close()
        }
    }

    /// The text of a file is only text.
    func testOpenedNotesHaveNoLink() async throws {
        _ = ThemeStore.shared
        let (window, view) = try await host(.notes, "see https://example.com")
        defer { window.close() }
        func find(_ view: NSView) -> NSTextView? { (view as? NSTextView) ?? view.subviews.lazy.compactMap(find).first }
        let text = try XCTUnwrap(find(view)), storage = try XCTUnwrap(text.textStorage)
        XCTAssertEqual(text.string, "see https://example.com")
        XCTAssertNil(storage.attribute(.link, at: 8, effectiveRange: nil))
        XCTAssertFalse(text.isAutomaticLinkDetectionEnabled)
        XCTAssertTrue(text.isEditable && text.allowsUndo)
    }

    /// For the eye.
    func testLooks() async throws {
        let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"]
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            NSApplication.shared.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            for (name, sheet, notes) in try sheets() {
                let (window, view) = try await host(sheet, notes)
                defer { window.close() }
                window.appearance = NSApp?.appearance
                view.layoutSubtreeIfNeeded()
                let picture = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: picture)
                let png = try XCTUnwrap(picture.representation(using: .png, properties: [:]))
                if let dir { try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(isDark ? "dark" : "light").png")) }
            }
        }
    }
}
