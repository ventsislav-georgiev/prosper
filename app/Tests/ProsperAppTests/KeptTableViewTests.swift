import AppKit
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp
@testable import ProsperEngineKernel

/// #3377: the table itself, in a window that is nowhere on screen.
@MainActor
final class KeptTableViewTests: XCTestCase {
    private typealias Rig = KeptTableRig

    @MainActor private final class Stage {
        let rig = Rig(), pane: KeptTablePane, window: NSWindow
        var ids: [KeptID] = [], inner: [KeptID] = []
        var controller: KeptTableController { pane.controller }
        var outline: KeptOutlineView { pane.controller.outline }

        init(width: CGFloat, height: CGFloat) {
            let model = rig.model
            ids = model.add([Rig.row("Health", 0x10, .uint8, [KeptChoice(value: "0", name: "Dead"), KeptChoice(value: "100", name: "Full")], color: .red),
                             Rig.row("Money", 0x20), KeptContent(name: "Player", data: nil, color: .blue)])
            inner = model.add([Rig.row("Speed", 0x30, .int16), Rig.row("Height", 0x40, .float)], at: .into(ids[2]))
            rig.source.values = [0x10: [100], 0x20: [7], 0x30: [1, 0], 0x40: [0, 0, 0x80, 0x3F]]
            pane = KeptTablePane(model: model)
            pane.frame = NSRect(x: 0, y: 0, width: width, height: height)
            window = NSWindow(contentRect: pane.frame, styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = pane
            pane.layoutSubtreeIfNeeded()
        }
        func names() -> [String] { controller.shown.map { rig.model.list[$0]?.name ?? "?" } }
        func select(_ ids: KeptID...) {
            outline.selectRowIndexes(IndexSet(controller.shown.indices.filter { ids.contains(controller.shown[$0]) }), byExtendingSelection: false)
        }
        func cell(_ id: KeptID, _ column: KeptColumn) throws -> KeptCell {
            let row = try XCTUnwrap(controller.shown.firstIndex(of: id)), n = try XCTUnwrap(KeptColumn.allCases.firstIndex(of: column))
            return try XCTUnwrap(outline.view(atColumn: n, row: row, makeIfNecessary: true) as? KeptCell)
        }
        func item(_ path: String..., in menu: NSMenu) throws -> NSMenuItem {
            var menu = menu, item: NSMenuItem?
            for title in path {
                item = try XCTUnwrap(menu.items.first { $0.title == title }, title)
                if let below = item?.submenu { menu = below }
            }
            return try XCTUnwrap(item)
        }
    }

    private func stage(width: CGFloat = 700, height: CGFloat = 400) -> Stage {
        let s = Stage(width: width, height: height)
        addTeardownBlock { @MainActor in s.rig.model.setTarget(nil); s.window.contentView = nil }
        return s
    }
    private func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }

    func testGroupsHaveTheirRowsBelowThemAndStayClosed() throws {
        let s = stage()
        XCTAssertEqual(s.names(), ["Health", "Money", "Player", "Speed", "Height"])
        XCTAssertEqual(s.outline.level(forRow: 3), 1)
        s.outline.collapseItem(s.outline.item(atRow: 2))
        XCTAssertFalse(s.rig.model.list.isOpen(s.ids[2]))
        s.rig.model.rename([s.ids[1]], to: "Gold")
        XCTAssertEqual(s.names(), ["Health", "Gold", "Player"], "still closed after a change")
        s.rig.model.setFilter("spe")
        XCTAssertEqual(s.names(), ["Player", "Speed"], "a filter looks into closed rows")
        s.rig.model.setFilter("")
        XCTAssertEqual(s.names().count, 3)
    }

    func testItReadsOnlyWhileTheWindowIsSeen() async throws {
        let s = stage(), model = s.rig.model
        model.setTarget(s.rig.source)
        s.pane.isSeen = { _ in false }
        XCTAssertFalse(model.isReading)
        s.pane.isSeen = { _ in true }
        await s.rig.eventually("read") { s.rig.clock.waits == 1 }
        XCTAssertEqual(try s.cell(s.ids[0], .value).label.stringValue, "Full")
        s.pane.isHidden = true
        XCTAssertFalse(model.isReading)
        s.pane.isHidden = false
        XCTAssertTrue(model.isReading)
        s.window.contentView = nil
        XCTAssertFalse(model.isReading)
    }

    func testOnlyTheRowsInTheViewAreAskedFor() async throws {
        let s = stage(height: 160)
        s.rig.model.add((0..<500).map { Rig.row("n\($0)", 0x1000 + UInt64($0)) })
        s.rig.model.setTarget(s.rig.source)
        s.pane.isSeen = { _ in true }
        await s.rig.eventually("read") { s.rig.clock.waits == 1 }
        let count = s.rig.source.asked.first?.count ?? 0
        XCTAssertGreaterThan(count, 2)
        XCTAssertLessThan(count, 40)
    }

    func testOnlyTheCellThatDiffersIsTouched() async throws {
        let s = stage()
        s.rig.model.setTarget(s.rig.source)
        s.pane.isSeen = { _ in true }
        await s.rig.eventually("read") { s.rig.clock.waits == 1 }
        _ = try s.cell(s.ids[1], .value)
        let before = s.controller.changedCells
        s.rig.source.values[0x20] = [8]
        s.rig.clock.tick()
        await s.rig.eventually("again") { s.rig.clock.waits == 2 }
        XCTAssertEqual(s.controller.changedCells, before + 1)
        XCTAssertEqual(try s.cell(s.ids[1], .value).label.stringValue, "8")
        XCTAssertEqual(try s.cell(s.ids[1], .value).content?.isChanged, true)
    }

    func testTheEndOfTheProgramIsSaid() throws {
        let s = stage()
        XCTAssertTrue(s.pane.message.isHidden)
        s.rig.model.programEnded()
        XCTAssertEqual(s.pane.message.stringValue, "The program has ended. The rows stay.")
        XCTAssertFalse(s.pane.message.isHidden)
        XCTAssertEqual(s.names().count, 5)
        XCTAssertEqual(try s.cell(s.ids[0], .name).content?.isDim, true)
    }

    func testDragIntoOutOfAndBetweenGroups() throws {
        let s = stage(), group = try XCTUnwrap(s.outline.item(atRow: 2))
        s.controller.carry([s.ids[1]])
        XCTAssertTrue(s.controller.drop(on: group, 1))
        XCTAssertEqual(s.names(), ["Health", "Player", "Speed", "Money", "Height"])
        s.controller.carry([s.inner[0], s.inner[1]])
        XCTAssertTrue(s.controller.drop(on: nil, 0))
        XCTAssertEqual(s.names(), ["Speed", "Height", "Health", "Player", "Money"])
        s.controller.carry([s.ids[2]])
        let inside = try XCTUnwrap(s.outline.item(atRow: 4))
        XCTAssertFalse(s.controller.drop(on: inside, NSOutlineViewDropOnItemIndex), "a group into its own row")
        XCTAssertEqual(s.rig.model.list.undoAct, KeptAct(kind: .move, rows: 2))
        s.controller.carry([])
        XCTAssertFalse(s.controller.drop(on: nil, 0))
    }

    func testANameIsTypedInTheCell() throws {
        let s = stage()
        s.select(s.ids[0], s.ids[1])
        s.window.makeFirstResponder(s.outline)
        s.outline.keyDown(with: try key(36, "\r"))
        var cell = try s.cell(s.ids[0], .name)
        XCTAssertTrue(cell.label.isEditable)
        s.rig.model.onValues?()
        cell.label.currentEditor()?.string = "Both"
        s.window.makeFirstResponder(s.outline)
        XCTAssertEqual(s.names().prefix(2), ["Both", "Both"])
        XCTAssertEqual(s.rig.model.list.undoAct, KeptAct(kind: .name, rows: 2))
        s.controller.beginRename([s.ids[2]])
        cell = try s.cell(s.ids[2], .name)
        cell.label.currentEditor()?.string = "No"
        XCTAssertTrue(s.controller.control(cell.label, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertEqual(s.names()[2], "Player")
    }

    func testKeysOnlyWhileTheTableHasThem() throws {
        let s = stage()
        s.select(s.ids[1])
        s.window.makeFirstResponder(s.pane.field)
        XCTAssertFalse(s.outline.performKeyEquivalent(with: try key(8, "c", .command)))
        XCTAssertNil(s.rig.clipboard)
        s.window.makeFirstResponder(s.outline)
        XCTAssertTrue(s.outline.performKeyEquivalent(with: try key(8, "c", .command)))
        XCTAssertTrue(s.outline.performKeyEquivalent(with: try key(9, "v", .command)))
        XCTAssertEqual(s.names(), ["Health", "Money", "Money", "Player", "Speed", "Height"])
        XCTAssertEqual(s.outline.selectedRowIndexes, [2], "what was pasted is chosen")
        s.outline.keyDown(with: try key(51, "\u{7F}"))
        XCTAssertEqual(s.names().count, 5)
    }

    func testTheMenuOfARow() throws {
        let s = stage(), model = s.rig.model
        XCTAssertFalse(try s.item("Show Bytes", in: s.controller.menu(at: 1)).isEnabled, "nobody can show them")
        var shown: [UInt64] = []
        s.rig.model.onShowBytes = { shown.append($0) }      // #3445
        let menu = s.controller.menu(at: 1)
        try (s.item("Show Bytes", in: menu) as? ProcessMenuItem)?.press()
        if case .at(let address)? = model.list.address(of: s.ids[1]) { XCTAssertEqual(shown, [address]) } else { XCTAssertEqual(shown, []) }
        XCTAssertFalse(try s.item("Show Code Here", in: menu).isEnabled, "#3481: nobody can show it")
        var code: [UInt64] = []
        s.rig.model.onShowCode = { code.append($0) }
        try (s.item("Show Code Here", in: s.controller.menu(at: 1)) as? ProcessMenuItem)?.press()
        XCTAssertEqual(code, shown)
        XCTAssertFalse(try s.item("Used By\u{2026}", in: menu).isEnabled, "nothing here can tell")        // #3485
        XCTAssertEqual(s.controller.selected, [s.ids[1]], "the row under the pointer")
        try (s.item("Show Value", "Binary (0 and 1)", in: menu) as? ProcessMenuItem)?.press()
        XCTAssertEqual(model.list[s.ids[1]]?.data?.show, .binary)
        try (s.item("Color", "Yellow", in: menu) as? ProcessMenuItem)?.press()
        XCTAssertEqual(model.list[s.ids[1]]?.color, .yellow)
        try (s.item("Type", "Decimal, 4 bytes", in: menu) as? ProcessMenuItem)?.press()
        XCTAssertEqual(model.list[s.ids[1]]?.data?.kind, .number(.float))
        let again = s.controller.menu(at: 1)
        XCTAssertFalse(try s.item("Show Value", "With Sign", in: again).isEnabled, "a decimal has its sign")
        XCTAssertEqual(try s.item("Color", "Yellow", in: again).state, .on)
        let group = s.controller.menu(at: 2)
        for title in ["Type", "Show Value", "Set Value", "Names for Values\u{2026}"] { XCTAssertFalse(try s.item(title, in: group).isEnabled, title) }
        let none = s.controller.menu(at: -1)
        for title in ["Copy", "Delete", "Color"] { XCTAssertFalse(try s.item(title, in: none).isEnabled, title) }
        XCTAssertTrue(try s.item("Paste", in: none).isEnabled)
    }

    func testTheNamesOfAValueAreOffered() throws {
        let s = stage(), cell = try s.cell(s.ids[0], .value)
        XCTAssertFalse(cell.button.isHidden)
        XCTAssertFalse(cell.button.isEnabled)
        XCTAssertFalse(try s.item("Set Value", in: s.controller.menu(at: 0)).isEnabled)
        var taken: [String] = []
        s.rig.model.onChoose = { taken.append($1.value) }
        XCTAssertTrue(cell.button.isEnabled)
        XCTAssertTrue(try s.cell(s.ids[1], .value).button.isHidden)
        try (s.item("Set Value", "Dead (0)", in: s.controller.menu(at: 0)) as? ProcessMenuItem)?.press()
        XCTAssertEqual(taken, ["0"])
    }

    func testTheSheetStaysOpenUntilAllOfItIsRight() throws {
        let s = stage()
        var sheets: [KeptChoicesWindow] = []
        s.controller.present = { sheet, _ in (sheet as? KeptChoicesWindow).map { sheets.append($0) } }
        s.controller.editChoices([s.ids[0]])
        let sheet = try XCTUnwrap(sheets.first)
        XCTAssertEqual(sheet.text.string, "0 = Dead\n100 = Full")
        sheet.text.string = "0 = Dead\n1"
        sheet.take()
        XCTAssertEqual(sheet.fault.stringValue, "Line 2: Write a value, an equal sign and a name, as in 1 = On.")
        XCTAssertEqual(s.rig.model.choices(of: [s.ids[0]]).count, 2)
        sheet.text.string = "5 = Five"
        sheet.take()
        XCTAssertEqual(s.rig.model.choices(of: [s.ids[0]]).map(\.name), ["Five"])
    }

    /// At the least width and at each text size: a text that is cut has all of it in its tooltip, and no header is cut.
    func testNothingIsCutWithoutATooltip() throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [1, 1.5] as [CGFloat] {
            ThemeRuntime.scale = size
            let s = stage(width: 320)
            s.rig.model.rename([s.ids[1]], to: "A name that is much longer than its column can ever be")
            for c in s.outline.tableColumns {
                c.width = c.minWidth
                for arrow in ["", " \u{2191}"] {
                    let title = ProcessHeaderCell.text(c.headerCell.stringValue + arrow, isOn: true).size().width
                    XCTAssertLessThanOrEqual(ceil(title) + 1, c.width - sz(12), "\(c.headerCell.stringValue) \(size)")
                }
            }
            var cut = 0
            for id in s.controller.shown {
                for column in KeptColumn.allCases {
                    let cell = try s.cell(id, column)
                    cell.layoutSubtreeIfNeeded()
                    guard cell.label.intrinsicContentSize.width > cell.label.frame.width else { continue }
                    cut += 1
                    XCTAssertTrue(cell.toolTip?.hasPrefix(cell.label.stringValue) == true, cell.label.stringValue)
                }
            }
            XCTAssertGreaterThan(cut, 0)
        }
    }

    /// #3495: the longest one, at the width the column has at first.
    func testForeignBitsToBeCheckedFitTheirColumn() throws {
        _ = ThemeStore.shared
        let s = stage()
        var theirs = KeptContent(name: "Flags", data: KeptData(place: .address(0x50), kind: .bits(try XCTUnwrap(KeptBits(first: 7, count: 64)))))
        theirs.asksWhichBits = true
        let id = try XCTUnwrap(s.rig.model.add([theirs]).first)
        s.pane.layoutSubtreeIfNeeded()
        let label = try s.cell(id, .kind).label
        label.superview?.layoutSubtreeIfNeeded()
        XCTAssertEqual(label.stringValue, "Check: 64 bits, from bit 7")
        XCTAssertGreaterThanOrEqual(label.frame.width, ceil(label.intrinsicContentSize.width) + 1)
    }

    /// For the eye.
    func testLooks() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            NSApplication.shared.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let s = stage(width: 760, height: 300), model = s.rig.model
            s.pane.appearance = NSApp?.appearance
            model.onChoose = { _, _ in }
            model.add([Rig.row("Flags", 0x50, .uint8), Rig.row("Cannot be read", 0x60, .double, color: .gray),
                       KeptContent(name: "Lives", data: KeptData(place: .library(.program, PlaceDistance(0x1A2B)), kind: .int32), color: .green)])
            if let flags = model.children[nil]?.dropFirst(3).first { model.setShow([flags], .binary) }
            s.rig.source.values[0x50] = [0b1010_0101]
            model.setTarget(s.rig.source)
            s.pane.isSeen = { _ in true }
            await s.rig.eventually("read") { s.rig.clock.waits == 1 }
            s.rig.source.values[0x20] = [8]
            s.rig.clock.tick()
            await s.rig.eventually("again") { s.rig.clock.waits == 2 }
            s.select(s.inner[0])
            s.pane.layoutSubtreeIfNeeded()
            let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1520, pixelsHigh: 600, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            picture.size = s.pane.bounds.size
            s.pane.cacheDisplay(in: s.pane.bounds, to: picture)
            try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("look-\(isDark ? "dark" : "light").png"))
        }
    }
}
