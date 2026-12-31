import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3238: the search box that can be switched off, its button and its start; and the two fields of the status bar. In the window
/// the app builds, which is never ordered in.
@MainActor
final class ProcessSearchBoxTests: XCTestCase {
    @MainActor private final class Stage {
        let feed: ProcessFeed = {
            var numbers = ProcessNumbers(cpuSeconds: 1, memory: 1 << 20, diskRead: 0, diskWritten: 0)
            numbers.residentMemory = 3 << 20
            let first = ProcessRow(id: ProcessIdentity(pid: 11, startSeconds: 10, startMicroseconds: 0), parentPID: 0, userID: 501, user: "example", state: .running,
                                   nice: 0, name: "launcher", path: nil, numbers: numbers, rates: ProcessRates(cpu: 0, diskRead: 0, diskWritten: 0))
            return ProcessFeed([first, fakeProcess(12, parent: 11, name: "shell"), fakeProcess(15, name: "other", cpu: nil)])
        }()
        let w = ProcessInspectorWindow(), mac = FakeTotals(), window: NSWindow, model: ProcessInspectorModel
        /// Who had the keys when the window was brought up.
        var first = "", kept: [ProcessFrame.Settings] = []
        var frame: ProcessFrame { model.frame }

        init(_ setting: @escaping (inout ProcessFrame.Settings) -> Void) throws {
            let feed = feed, mac = mac
            var before = ""
            w.present = { before = Self.keys($0) }
            w.rememberFrame = { $0.setContentSize(NSSize(width: 980, height: 420)) }
            w.isCovered = { _ in false }
            w.makeModel = {
                let model = feed.model(totals: mac.book())
                model.frame.change(setting)
                return model
            }
            w.extLive = true
            w.show()
            window = try XCTUnwrap(w.window)
            model = try XCTUnwrap(w.model)
            first = before
            model.frame.keep = { [unowned self] in kept.append($0) }
        }
        static func keys(_ window: NSWindow) -> String {
            ((window.firstResponder as? NSTextView)?.delegate as? NSView ?? window.firstResponder as? NSView)?.accessibilityLabel() ?? "nobody"
        }
        var keys: String { Self.keys(window) }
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
        var field: NSTextField? { views(NSTextField.self).first { $0.isEditable } }
        var editor: NSTextView? { field?.currentEditor() as? NSTextView }
        func strip(_ label: String) -> ProcessStripView? { views(ProcessStripView.self).first { $0.accessibilityLabel() == label } }
        func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                                           context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        }
        func escape() { editor?.doCommand(by: #selector(NSResponder.cancelOperation(_:))) }
        func text(_ field: ProcessStatusField) -> String? {
            ProcessStatusBar.fields(frame.numbers, selected: model.actions.selection.count, on: frame.settings.fields).first { $0.id == field.rawValue }?.text
        }
    }

    private func stage(_ setting: @escaping (inout ProcessFrame.Settings) -> Void = { _ in }) async throws -> Stage {
        let s = try Stage(setting)
        addTeardownBlock { @MainActor in s.w.window?.close() }
        await eventually("first") { s.feed.waits.count == 1 }
        await s.settle()
        return s
    }

    func testSwitchedOffItClearsTheSearchAndItsRoomIsTheButtons() async throws {
        let s = try await stage(), wide = try XCTUnwrap(s.strip("Toolbar")?.frame.width)
        s.model.type("other")
        (s.frame.services.list.filter, s.frame.network.list.filter) = ("a", "b")
        await eventually("searched") { s.model.rows.count == 1 }
        ProcessCommand.searchBox.run(in: s.model)
        XCTAssertEqual([s.model.search.text, s.frame.services.list.filter, s.frame.network.list.filter], ["", "", ""], "no tab keeps a hidden search")
        await eventually("every row is back") { s.model.rows.count == 3 }
        await s.settle()
        XCTAssertTrue(s.field == nil)
        XCTAssertGreaterThan(try XCTUnwrap(s.strip("Toolbar")?.frame.width), wide + 100)
        XCTAssertEqual(s.kept.map(\.hasSearchBox), [false])
        XCTAssertEqual(ProcessCommand.searchBox.look(in: s.model).isOn, false)
        ProcessCommand.searchBox.run(in: s.model)
        await s.settle()
        XCTAssertTrue(s.field != nil)
        XCTAssertEqual(s.kept.map(\.hasSearchBox), [false, true])
    }

    func testFindBringsItForThisTimeAndEscapeTakesItAway() async throws {
        let s = try await stage { $0.hasSearchBox = false }
        XCTAssertTrue(s.field == nil)
        XCTAssertTrue(s.window.performKeyEquivalent(with: try s.key(3, "f", .command)))
        XCTAssertEqual(s.keys, "Search processes", "at once: the next key is for it")
        s.model.type("other")
        await eventually("searched") { s.model.rows.count == 1 }
        s.escape()
        XCTAssertEqual(s.model.search.text, "")
        XCTAssertTrue(s.frame.isSearchBrought, "the first Escape is for the text")
        await s.settle()
        s.escape()
        XCTAssertEqual(s.keys, "Processes")
        await s.settle()
        XCTAssertTrue(s.field == nil)
        XCTAssertEqual(s.kept, [], "it is still switched off")
        // The box that is switched on stays.
        ProcessCommand.searchBox.run(in: s.model)
        s.model.find()
        await s.settle()
        s.escape()
        XCTAssertEqual(s.keys, "Processes")
        await s.settle()
        XCTAssertTrue(s.field != nil)
    }

    func testOnAnotherTabAndWithoutTheToolbar() async throws {
        let s = try await stage { $0.hasSearchBox = false; $0.tab = ProcessTab.services.name; $0.showsToolbar = false }
        s.model.find()
        XCTAssertEqual(s.keys, "Search services")
        s.frame.services.list.filter = "x"
        s.escape()
        XCTAssertEqual(s.frame.services.list.filter, "")
        XCTAssertTrue(s.frame.isSearchBrought)
        s.escape()
        await s.settle()
        XCTAssertTrue(s.field == nil)
    }

    func testTabPassesOverABoxThatIsNotThere() async throws {
        let s = try await stage { $0.hasSearchBox = false }
        s.model.focusTable?(false)
        XCTAssertTrue(s.model.tab(from: .table, back: true))
        XCTAssertEqual(s.keys, "Toolbar")
        XCTAssertTrue(s.model.tab(from: .bar, back: false))
        XCTAssertEqual(s.keys, "Processes")
        s.model.find()
        s.model.focusTable?(false)
        XCTAssertTrue(s.model.tab(from: .table, back: true))
        XCTAssertEqual(s.keys, "Search processes", "one that was brought is a stop")
    }

    func testTheButtonFindDoesWhatCommandFDoes() async throws {
        XCTAssertFalse(ProcessToolList.usual.contains("find"))
        let s = try await stage { $0.tools = ["find"]; $0.hasSearchBox = false }
        let button = try XCTUnwrap(s.strip("Toolbar")?.buttons.first)
        XCTAssertEqual(button.item.title, "Find")
        button.performClick(nil)
        XCTAssertEqual(s.keys, "Search processes")
        s.model.choice.openChooser()
        s.model.focusTable?(false)
        s.model.find()
        XCTAssertNotEqual(s.keys, "Search processes", "nothing under a panel")
    }

    func testTheWindowStartsWithTheKeysInTheBox() async throws {
        let usual = try await stage()
        XCTAssertNotEqual(usual.first, "Search processes")
        for hasBox in [true, false] {
            let s = try await stage { $0.startsInSearch = true; $0.hasSearchBox = hasBox }
            XCTAssertEqual(s.first, "Search processes", "before the window comes, so no key is lost")
            XCTAssertEqual(s.keys, "Search processes", "and the first reading leaves them there")
            XCTAssertEqual(s.frame.isSearchBrought, !hasBox)
            s.editor?.insertText("oth", replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertEqual(s.model.search.text, "oth")
        }
        ProcessCommand.startInSearch.run(in: usual.model)
        XCTAssertEqual(usual.kept.map(\.startsInSearch), [true])
    }

    // MARK: the status bar

    func testTheOpenFilesAreReadOnlyWhileTheyAreShown() async throws {
        let s = try await stage()
        XCTAssertEqual(s.mac.filesAsked, 0)
        XCTAssertFalse(ProcessStatusField.usual.contains(.openFiles) || ProcessStatusField.usual.contains(.selectedResident))
        ProcessCommand.field(.openFiles).run(in: s.model)
        await eventually("read at once") { s.mac.filesAsked == 1 && s.text(.openFiles) == "Open files: \(9_587.formatted())" }
        ProcessCommand.field(.openFiles).run(in: s.model)
        let waits = s.feed.waits.count
        s.mac.pass()
        s.feed.go()
        await eventually("next") { s.feed.waits.count == waits + 1 }
        XCTAssertEqual(s.mac.filesAsked, 1)
        XCTAssertGreaterThan(try XCTUnwrap(OpenFileCount.read()), 0, "macOS tells it without rights")
    }

    func testTheResidentMemoryOfTheSelection() async throws {
        let s = try await stage { $0.fields = [.selectedResident] }
        XCTAssertEqual(s.text(.selectedResident), "Selected resident: \u{2013}")
        let rows = s.model.rows.filter { [11, 15].contains($0.id.pid) }
        XCTAssertEqual(rows.count, 2)
        s.model.actions.select(rows.map(\.id))
        s.model.tellList()
        XCTAssertEqual(s.text(.selectedResident), "Selected resident: \(StatsFormat.bytes(Double(3 << 20)))")
        XCTAssertEqual(s.frame.numbers.list.untoldResident, 1, "macOS does not tell that of the other one")
        XCTAssertNil(s.frame.numbers.list.selectedMemory, "that field is off")
    }
}
