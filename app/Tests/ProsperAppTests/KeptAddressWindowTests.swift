import AppKit
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp
@testable import ProsperEngineKernel

/// #3488: the sheet for an address and the menu of a pointer row, in windows that are nowhere on screen.
@MainActor
final class KeptAddressWindowTests: XCTestCase {
    private typealias Rig = KeptTableRig

    private func rig(_ steps: [Int64] = [0x10, -8]) -> (Rig, KeptID) {
        let rig = Rig(), ids = rig.model.add([steps.isEmpty ? Rig.row("plain", 0x1000) : KeptFollowTests.row("led", .address(0x1000), steps)])
        rig.source.values = [0x1000: KeptFollowTests.pointer(0x2000), 0x2010: KeptFollowTests.pointer(0x3000), 0x2FF8: [5]]
        rig.model.onScreen = { ids }
        rig.model.undoManager = { [undo = rig.undo] in undo }
        rig.model.setTarget(rig.source)
        rig.model.setOnScreen(true)
        addTeardownBlock { @MainActor in rig.model.setTarget(nil) }
        eventually("read") { rig.clock.waits == 1 }
        return (rig, ids[0])
    }
    /// These rows are not async: XCTest ends the process ("freed pointer was not the last allocation") when an async one moves the keys
    /// into a field.
    private func eventually(_ what: String, _ isSo: () -> Bool) {
        let end = ContinuousClock.now + .seconds(30)
        while !isSo(), ContinuousClock.now < end { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.002)) }
        XCTAssertTrue(isSo(), what)
    }
    private func type(_ text: String, _ field: NSTextField, _ sheet: KeptAddressWindow) {
        field.stringValue = text
        sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
    }
    private func leads(_ sheet: KeptAddressWindow) -> [String] { sheet.steps.map(\.leads.stringValue) }

    func testItShowsEachStepAndWhereItLeadsNow() {
        let (rig, id) = rig(), sheet = KeptAddressWindow(id, in: rig.model)
        XCTAssertEqual(sheet.address.stringValue, "1000")
        XCTAssertEqual(sheet.follows.state, .on)
        XCTAssertEqual(sheet.steps.map(\.field.stringValue), ["+10", "-8"])
        XCTAssertEqual(leads(sheet), ["leads to 2010", "leads to 2FF8"])
        type("+18", sheet.steps[0].field, sheet)
        XCTAssertEqual(leads(sheet), ["leads to 2018", "not known yet"], "what lies there nobody has read")
        type("+10", sheet.steps[0].field, sheet)
        type("0", sheet.steps[1].field, sheet)
        XCTAssertEqual(leads(sheet), ["leads to 2010", "leads to 3000"])
        rig.source.values[0x2010] = KeptFollowTests.pointer(0)
        rig.clock.tick()
        eventually("read again") { rig.clock.waits == 2 }
        XCTAssertEqual(leads(sheet).first, "leads to 2010")
        type("-8", sheet.steps[1].field, sheet)
        XCTAssertEqual(leads(sheet), ["leads to 2010", "leads nowhere"], "as it is now, while the sheet is open")
        type("1008", sheet.address, sheet)
        XCTAssertEqual(leads(sheet), ["not known yet", "not known yet"])
        sheet.leave()
        XCTAssertTrue(rig.model.onSheet == nil)
    }

    func testAWrongFieldKeepsItOpenAndNamesTheStep() {
        let (rig, id) = rig(), sheet = KeptAddressWindow(id, in: rig.model), acts = rig.model.list.acts
        func fault(_ text: String, _ field: NSTextField) -> String {
            let old = field.stringValue
            field.stringValue = text
            sheet.take()
            field.stringValue = old
            return sheet.fault.stringValue
        }
        XCTAssertEqual(fault("xyz", sheet.steps[1].field), "Step 2: A hexadecimal number belongs here.")
        XCTAssertEqual(fault("", sheet.steps[0].field), "Step 1: Type a number, or 0 to go on where the pointer leads.")
        XCTAssertTrue(fault("+FFFFFFFFFFFFFFFF+1", sheet.steps[1].field).hasPrefix("Step 2: "))
        XCTAssertTrue(fault("", sheet.address).hasPrefix("Address: "))
        rig.event { rig.model.delete([id]) }
        sheet.take()
        XCTAssertEqual(sheet.fault.stringValue, KeptAddressWindow.gone)
        XCTAssertGreaterThan(rig.model.list.acts, acts)
    }

    func testOneChangeIsOneStepOfTheUndo() throws {
        let (rig, id) = rig(), sheet = KeptAddressWindow(id, in: rig.model), old = rig.model.list[id]?.data, acts = rig.model.list.acts
        sheet.address.stringValue = "2000"
        sheet.steps[0].field.stringValue = "20"
        sheet.add()
        XCTAssertEqual(sheet.steps.map(\.field.stringValue), ["20", "-8", "+0"])
        rig.event { sheet.take() }
        XCTAssertEqual(sheet.fault.stringValue, "")
        XCTAssertEqual(rig.model.list[id]?.data, KeptData(place: .address(0x2000), kind: .number(.uint8), path: KeptPath([0x20, -8, 0].map { PlaceDistance($0) })))
        XCTAssertEqual(rig.model.list.acts, acts + 1)
        XCTAssertEqual(rig.undo.undoActionName, "Change Address of Row")
        rig.undo.undo()
        XCTAssertEqual(rig.model.list[id]?.data, old)
        rig.undo.redo()
        XCTAssertEqual(rig.model.list[id]?.data?.path?.steps.count, 3)

        let plain = KeptAddressWindow(id, in: rig.model)
        plain.follows.state = .off
        plain.switchFollows()
        XCTAssertTrue(plain.scroll.isHidden && !plain.addStep.isEnabled && !plain.removeStep.isEnabled)
        rig.event { plain.take() }
        XCTAssertTrue(rig.model.list[id]?.data != nil && rig.model.list[id]?.data?.path == nil)
    }

    func testStepsComeAndGoUpToTheLimit() {
        let (rig, id) = rig([]), sheet = KeptAddressWindow(id, in: rig.model)
        XCTAssertEqual(sheet.follows.state, .off)
        XCTAssertTrue(sheet.steps.isEmpty)
        sheet.follows.state = .on
        sheet.switchFollows()
        XCTAssertEqual(sheet.steps.map(\.field.stringValue), ["+0"])
        XCTAssertFalse(sheet.removeStep.isEnabled, "one step is the least")
        sheet.removeLast()
        XCTAssertEqual(sheet.steps.count, 1)
        for _ in 0..<70 { sheet.add() }
        XCTAssertEqual(sheet.steps.count, KeptPath.limit)
        XCTAssertFalse(sheet.addStep.isEnabled)
        XCTAssertTrue(sheet.removeStep.isEnabled)
        sheet.removeLast()
        XCTAssertEqual(sheet.steps.count, KeptPath.limit - 1)
        XCTAssertTrue(sheet.addStep.isEnabled)
        XCTAssertGreaterThan(sheet.scroll.documentView?.frame.height ?? 0, sheet.scroll.frame.height, "more than fit can be scrolled to")
        sheet.contentView?.layoutSubtreeIfNeeded()
        for step in sheet.steps { XCTAssertGreaterThan(step.name.frame.width, step.name.intrinsicContentSize.width, step.name.stringValue) }
    }

    func testReturnSavesAndEscapeLeaves() {
        let (rig, id) = rig(), sheet = KeptAddressWindow(id, in: rig.model)
        let buttons = (sheet.contentView?.subviews ?? []).compactMap { $0 as? NSButton }
        XCTAssertEqual(buttons.first { $0.keyEquivalent == "\r" }?.title, "Save")
        XCTAssertEqual(buttons.first { $0.keyEquivalent == "\u{1B}" }?.title, "Cancel")
    }

    // MARK: the table

    private func pane(_ rig: Rig, width: CGFloat = 700) -> (KeptTablePane, NSWindow) {
        let pane = KeptTablePane(model: rig.model)
        pane.isSeen = { _ in true }
        pane.frame = NSRect(x: 0, y: 0, width: width, height: 300)
        let window = NSWindow(contentRect: pane.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        pane.layoutSubtreeIfNeeded()
        addTeardownBlock { @MainActor in window.contentView = nil }
        return (pane, window)
    }

    func testTheMenuMeansTheValueAndHasThePointersOfEachStep() throws {
        let (rig, id) = rig(), (pane, window) = pane(rig)
        var shown: [UInt64] = []
        rig.model.onShowBytes = { shown.append($0) }
        let row = try XCTUnwrap(pane.controller.shown.firstIndex(of: id)), menu = pane.controller.menu(at: row)
        func item(_ title: String) throws -> ProcessMenuItem { try XCTUnwrap(menu.items.first { $0.title == title } as? ProcessMenuItem, title) }
        try item("Show Bytes").press()
        let below = try XCTUnwrap(menu.items.first { $0.title == "Show Bytes of a Pointer" }?.submenu)
        XCTAssertEqual(below.items.map(\.title), ["Step 1: 1000", "Step 2: 2010"])
        for item in below.items { (item as? ProcessMenuItem)?.press() }
        XCTAssertEqual(shown, [0x2FF8, 0x1000, 0x2010])
        let titles = menu.items.map(\.title), copy = try XCTUnwrap(titles.firstIndex(of: "Copy"))
        XCTAssertEqual(titles[copy - 2], "Name This Address\u{2026}")
        var sheet: NSWindow?
        pane.controller.present = { new, over in
            XCTAssertTrue(over === window)
            sheet = new
        }
        try item(KeptAddressWindow.item).press()
        XCTAssertTrue(sheet is KeptAddressWindow)

        let plain = rig.model.add([Rig.row("plain", 0x50)])
        let other = pane.controller.menu(at: try XCTUnwrap(pane.controller.shown.firstIndex(of: plain[0])))
        XCTAssertFalse(other.items.contains { $0.title == "Show Bytes of a Pointer" })
        rig.model.programEnded()
        let ended = pane.controller.menu(at: row)
        XCTAssertEqual(ended.items.first { $0.title == "Show Bytes of a Pointer" }?.isEnabled, false)
    }

    // MARK: pictures

    func testPicturesForTheReport() throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] ?? Optional(NSTemporaryDirectory()) else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            NSApplication.shared.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let name = isDark ? "dark" : "light"
            func keep(_ view: NSView, _ what: String) throws {
                view.appearance = NSApp?.appearance
                view.layoutSubtreeIfNeeded()
                func page() throws -> NSBitmapImageRep {
                    let page = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width) * 2, pixelsHigh: Int(view.bounds.height) * 2, bitsPerSample: 8,
                        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                    page.size = view.bounds.size
                    return page
                }
                let drawn = try page(), picture = try page()
                view.cacheDisplay(in: view.bounds, to: drawn)
                // The window draws what lies behind its content, and it is not in the picture of a view.
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: picture)
                view.effectiveAppearance.performAsCurrentDrawingAppearance {
                    NSColor.windowBackgroundColor.setFill()
                    view.bounds.fill()
                }
                drawn.draw(in: view.bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
                NSGraphicsContext.restoreGraphicsState()
                print("PICTURE \(what)-\(name) " + (picture.representation(using: .png, properties: [:])?.base64EncodedString() ?? "-"))   // TEMP
                try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(what)-\(name).png"))
            }
            for width in [CGFloat(860), 560] {
                let (rig, _) = rig()
                let more = rig.event { rig.model.add([Rig.row("Plain", 0x2FF8), KeptFollowTests.row("Nowhere", .library(.program, PlaceDistance(0x1A2B)), [0x10]), KeptFollowTests.row("Broken", .address(0x1000), [0x10, 0, 0x20])]) }
                let shown = rig.model.children[nil] ?? []
                let (pane, _) = pane(rig, width: width)
                rig.model.onScreen = { shown }
                rig.clock.tick()
                eventually("read") { rig.clock.waits >= 2 }
                XCTAssertEqual(more.count, 3)
                try keep(pane, "list-\(Int(width))")
            }
            for steps in [[Int64(0x10)], [0x10, -8, 0, 0x20, 0x138, 8]] {
                let (rig, id) = rig(steps), sheet = KeptAddressWindow(id, in: rig.model)
                if steps.count == 1 {
                    sheet.steps[0].field.stringValue = "xyz"
                    sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: sheet.steps[0].field))
                    sheet.take()
                }
                try keep(try XCTUnwrap(sheet.contentView), "sheet-\(steps.count)")
            }
        }
    }
}
