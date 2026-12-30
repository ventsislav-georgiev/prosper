import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProtectedPrograms
@testable import StatsCore

/// #3372: the picker drawn, in a window that is never on screen.
@MainActor
final class ProcessLabViewTests: XCTestCase {
    private static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
    private struct Stage { let rig: LabRig, window: NSWindow, table: PlainListTable, list: ProcessLabTable }

    private func stage(_ size: NSSize, still: Bool = true) async throws -> Stage {
        _ = ThemeStore.shared
        let long = "/Users/example/Library/Application Support/Example Studio/Versions/14.2/Example Studio Helper.app/Contents/MacOS/Example Studio Helper With A Long Name"
        let r = LabRig([labSeen(412, "Shop", path: "/Applications/Shop.app/Contents/MacOS/Shop"), labSeen(977, "Example Studio Helper With A Long Name For Its Row (Renderer)", path: long, start: 200, intel: true),
                        labSeen(1_204, "api-server", path: "/Users/example/api/server", start: 201), labSeen(1_377, "Writer", path: "/Applications/Writer.app/Contents/MacOS/Writer", intel: true),
                        labSeen(98_211, "Paint", path: "/Applications/Paint.app/Contents/MacOS/Paint"), labSeen(2_040, "Vault", path: "/Applications/Vault.app/Contents/MacOS/Vault")],
                       apps: [412: "Shop", 1_377: "Writer", 98_211: "Paint"], recents: [ProcessLabRecent(path: "/Users/example/api/server", bundleID: nil)])
        r.mac.set(98_211, flags: LabMac.hardened)
        r.mac.set(2_040, .never(.listed(.passwords)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ProcessLabPickerView(picker: r.picker).environment(\._accessibilityReduceMotion, still))
        window.setContentSize(size)
        addTeardownBlock { @MainActor in
            r.picker.stop()
            window.contentView = nil
            window.close()
        }
        await r.open()
        await settle(window)
        let table = try XCTUnwrap(Self.views(PlainListTable.self, in: window.contentView).first)
        return Stage(rig: r, window: window, table: table, list: try XCTUnwrap(table.delegate as? ProcessLabTable))
    }
    private func settle(_ window: NSWindow) async {
        for _ in 0..<8 { window.contentView?.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
    }
    private func picture(_ window: NSWindow) throws -> NSBitmapImageRep {
        let page = try XCTUnwrap(window.contentView), wide = Int(page.bounds.width) * 2, high = Int(page.bounds.height) * 2
        let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: wide, pixelsHigh: high, bitsPerSample: 8, samplesPerPixel: 4,
                                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        picture.size = page.bounds.size
        page.cacheDisplay(in: page.bounds, to: picture)
        return picture
    }

    func testNoTextIsCutWithoutATooltip() async throws {
        for (size, still) in [(ProcessLabPickerView.smallestSize(scale: ThemeRuntime.scale), true), (ProcessLabPickerView.usualSize(scale: ThemeRuntime.scale), false)] {
            let s = try await stage(size, still: still)
            _ = try picture(s.window)
            XCTAssertEqual(s.table.numberOfRows, 6)
            XCTAssertEqual(s.table.rowHeight, 2 * ProcessTableLook(generation: 0).rowHeight)
            let cells = Self.views(ProcessLabCell.self, in: s.table)
            XCTAssertGreaterThan(cells.count, 2)
            var cut = 0
            for cell in cells {
                XCTAssertLessThanOrEqual(cell.frame.width, s.table.enclosingScrollView?.contentView.bounds.width ?? 0)
                for label in [cell.title, cell.line] {
                    XCTAssertLessThanOrEqual(label.frame.maxX, cell.bounds.width)
                    XCTAssertGreaterThan(label.frame.width, label === cell.line ? 40 : 20)
                    XCTAssertTrue(cell.bounds.contains(label.frame), "\(label.frame) in \(cell.bounds)")
                    guard label.intrinsicContentSize.width > label.frame.width else { continue }
                    cut += 1
                    XCTAssertTrue(label.toolTip?.contains(cell.title.stringValue) == true, label.stringValue)
                }
                for mark in cell.marks {
                    XCTAssertTrue(cell.bounds.contains(mark.frame) && mark.frame.width == mark.wanted.width, mark.word)
                    XCTAssertFalse(mark.frame.intersects(cell.title.frame))
                }
            }
            XCTAssertGreaterThan(cut, 0, "a long path is among them")
        }
    }

    /// The bars at the smallest size: none of their words is cut, and there is room to type.
    func testTheBarsFit() {
        _ = ThemeStore.shared
        func wide(_ text: String, _ size: CGFloat, _ weight: NSFont.Weight = .regular) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: sz(size), weight: weight)]).width.rounded(.up) + 1
        }
        let all = ProcessLabPickerView.smallestSize(scale: ThemeRuntime.scale).width
        let below = wide(ProcessLabPickerView.startTitle, 12, .semibold) + wide("Open", 12, .semibold) + 4 * sz(10) + wide("\(1_204.formatted()) of \(1_377.formatted()) programs", 11) + 3 * sz(8) + 2 * sz(8)
        XCTAssertLessThanOrEqual(below, all)
        XCTAssertGreaterThan(all - wide(ProcessLabPickerView.onlyMineTitle, 11) - sz(24) - 3 * sz(8), sz(180))
    }

    private func key(_ text: String, _ code: UInt16, _ held: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: held, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }

    func testTheKeys() async throws {
        let s = try await stage(ProcessLabPickerView.usualSize(scale: ThemeRuntime.scale)), r = s.rig
        XCTAssertEqual(r.names.first, "api-server")
        let field = try XCTUnwrap(Self.views(NSTextField.self, in: s.window.contentView).first(where: \.isEditable))
        func press(_ command: Selector) -> Bool { field.delegate?.control?(field, textView: NSTextView(), doCommandBy: command) ?? false }
        XCTAssertTrue(press(#selector(NSResponder.moveDown(_:))))
        XCTAssertTrue(s.window.firstResponder === s.table)
        XCTAssertEqual(r.picker.chosen?.name, "api-server")
        s.table.keyDown(with: try key("\u{F701}", 125))
        XCTAssertEqual(r.picker.chosen?.name, "Shop")
        s.table.keyDown(with: try key("\r", 36))
        XCTAssertEqual(r.hands.picked.map(\.name), ["Shop"])
        XCTAssertTrue(s.table.performKeyEquivalent(with: try key("c", 8, .command)))
        XCTAssertEqual(r.hands.copied, ["Shop\t412\tcom.example.shop\t/Applications/Shop.app/Contents/MacOS/Shop\t"])
        r.picker.search = "shop"
        s.table.keyDown(with: try key("\u{1B}", 53))
        XCTAssertTrue(r.picker.search.isEmpty && r.hands.left == 0)
        XCTAssertTrue(press(#selector(NSResponder.cancelOperation(_:))))
        XCTAssertEqual(r.hands.left, 1)
        // A refused one: selected and copied, and its menu says why.
        let last = try XCTUnwrap(r.picker.rows.firstIndex { $0.name == "Paint" })
        await settle(s.window)
        let menu = try XCTUnwrap(s.list.menu(row: last)), open = try XCTUnwrap(menu.items.first)
        XCTAssertTrue(!open.isEnabled && open.toolTip == ProcessLabRefusal.hardened.words)
        XCTAssertEqual(r.picker.chosen?.name, "Paint")
        s.table.keyDown(with: try key("\r", 36))
        XCTAssertEqual(r.hands.picked.count, 1)
        XCTAssertTrue(s.list.menu(row: 99) == nil)
    }

    /// Rows that come above leave the selected row selected in the table too.
    func testTheTableFollowsTheList() async throws {
        let s = try await stage(ProcessLabPickerView.usualSize(scale: ThemeRuntime.scale)), r = s.rig
        r.picker.select(labID(1_377))
        r.mac.start(labSeen(3_000, "aaa", path: "/opt/aaa", start: 300))
        await eventually("it comes") { s.table.numberOfRows == 7 }
        await settle(s.window)
        XCTAssertEqual(r.picker.selected, labID(1_377))
        XCTAssertEqual(s.table.selectedRow, r.picker.rows.firstIndex { $0.id == labID(1_377) })
        r.picker.search = "no such program"
        await eventually("empty") { s.table.numberOfRows == 0 }
        XCTAssertEqual(r.picker.selected, labID(1_377), "the search only hides it")
    }

    /// For the eye.
    func testLooks() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        try await looks { try $1.write(to: URL(fileURLWithPath: dir).appendingPathComponent($0)) }
    }
    func looks(_ take: (String, Data) throws -> Void) async throws {
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            NSApplication.shared.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let s = try await stage(NSSize(width: 620, height: 380))
            s.window.contentView?.appearance = NSApp?.appearance
            s.rig.picker.select(labID(98_211))
            await settle(s.window)
            try take(isDark ? "look-dark.png" : "look-light.png", try XCTUnwrap(picture(s.window).representation(using: .png, properties: [:])))
        }
    }
}
