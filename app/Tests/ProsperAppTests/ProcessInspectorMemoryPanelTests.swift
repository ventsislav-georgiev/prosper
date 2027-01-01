import AppKit
import SwiftUI
@testable import ProsperApp
import XCTest

/// #3561: the menu entry and its panel. No window is ordered in and no menu is opened; there is no tool.
@MainActor
final class ProcessInspectorMemoryPanelTests: XCTestCase {
    @MainActor private final class Stage {
        let feed = ProcessFeed([fakeProcess(11, name: "launcher")]), mac = FakeTotals()
        let w = ProcessInspectorWindow(details: ProcessDetailWindows()), window: NSWindow, model: ProcessInspectorModel
        final class Kept { var all: [Bool] = [] }
        let kept = Kept()
        var desk: ProcessMemoryDesk { w.details.memory }

        init(isOffered: Bool, size: NSSize) throws {
            let feed = feed, mac = mac, kept = kept
            w.details.memory.use(ProcessMemoryDesk.Tools(keep: { kept.all.append($0) }), isOffered: isOffered, isOn: false)
            w.present = { _ in }
            w.rememberFrame = { $0.setContentSize(size) }
            w.isCovered = { _ in false }
            w.makeModel = {
                feed.model(signals: ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in "a test" }, start: { _ in nil }), columns: ProcessColumn.usual, totals: mac.book())
            }
            w.extLive = true
            w.show()
            window = try XCTUnwrap(w.window)
            model = try XCTUnwrap(w.model)
        }
        func settle() async {
            for _ in 0..<6 {
                window.contentView?.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        private func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
            guard let view else { return [] }
            return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
        }
        var buttons: [ProcessPanelButtonView] { views(ProcessPanelButtonView.self, in: window.contentView) }
        func items() throws -> [NSMenuItem] {
            ProcessMenu.menu(try XCTUnwrap(ProcessMenu.all.first { $0.name == "Tools" }).entries(in: model), in: model).items
        }
    }
    private func stage(isOffered: Bool = true, size: NSSize = NSSize(width: 980, height: 420)) async throws -> Stage {
        _ = ThemeStore.shared
        let s = try Stage(isOffered: isOffered, size: size)
        addTeardownBlock { @MainActor in s.w.window?.close() }
        await eventually("first") { s.feed.waits.count == 1 }
        await s.settle()
        return s
    }

    func testABuildWithoutTheToolHasNoEntry() async throws {
        let s = try await stage(isOffered: false)
        XCTAssertEqual(try s.items().last?.title, "Open Activity Monitor")
    }

    func testTheEntryOpensThePanelAndItsBoxIsTheSwitch() async throws {
        let s = try await stage(), item = try XCTUnwrap(try s.items().last as? ProcessMenuItem)
        XCTAssertEqual(item.title, "Memory Contents\u{2026}")
        XCTAssertEqual(item.state, .off)
        XCTAssertTrue(try s.items().dropLast().last?.isSeparatorItem == true)
        item.press()
        XCTAssertTrue(s.model.choice.panel == .memory && s.model.isAsking)
        XCTAssertFalse(s.desk.isOn, "the entry itself turns nothing on")
        await s.settle()
        XCTAssertEqual(s.buttons.compactMap { $0.accessibilityLabel() }, ["Close"])
        XCTAssertTrue(s.model.frame.memory === s.desk, "one for all windows")
        let box = ProcessMemoryPanel(desk: s.model.frame.memory, choice: s.model.choice).isOn
        XCTAssertFalse(box.wrappedValue)
        box.wrappedValue = true
        XCTAssertTrue(box.wrappedValue && s.desk.isOn)
        XCTAssertEqual(try s.items().last?.state, .on)
        box.wrappedValue = false
        XCTAssertEqual(s.kept.all, [true, false])
        XCTAssertTrue(s.buttons.first?.accessibilityPerformPress() == true)
        XCTAssertTrue(s.model.choice.panel == nil)
        XCTAssertTrue(s.desk.isLive)
        s.w.extLive = false
        XCTAssertFalse(s.desk.isLive, "it ends with the Process Inspector")
    }

    /// M1 and M4 of the security review, word for word.
    func testWhatThePanelSays() {
        XCTAssertEqual(ProcessMemoryPanel.box, "Let me look into the memory of a program")
        XCTAssertEqual(ProcessMemoryPanel.about, [
            "Prosper asks you for each program. No agent can ask for this. An agent that may look at your screen sees what these windows show, and one that may click can use them.",
            "macOS may ask for your password too. After a yes to macOS, other programs with the same right can open your unprotected programs until you log out.",
        ])
    }

    func testThePanelFitsTheSmallestWindow() async throws {
        let s = try await stage(size: NSSize(width: 560, height: 360)), room = try XCTUnwrap(s.window.contentView)
        s.model.choice.openMemory()
        await s.settle()
        XCTAssertEqual(s.buttons.count, 1)
        for button in s.buttons { XCTAssertTrue(room.bounds.contains(button.convert(button.bounds, to: room))) }
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            NSApplication.shared.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            for (width, isOn) in [(980, true), (560, false)] as [(CGFloat, Bool)] {
                let s = try await stage(size: NSSize(width: width, height: 360))
                s.window.contentView?.appearance = NSApp?.appearance
                s.desk.turn(on: isOn)
                s.model.choice.openMemory()
                await s.settle()
                let file = dir.appendingPathComponent("\(isDark ? "dark" : "light")-memory-\(Int(width)).png")
                try ProcessToolbarTests.picture(try XCTUnwrap(s.window.contentView), to: file)
                s.w.window?.close()
            }
        }
    }
}
