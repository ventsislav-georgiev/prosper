import AppKit
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp
@testable import ProsperEngineKernel

/// #3508: rows below that are held, let go, written and hidden with the one above, and moved rows, by the hand, in the table and in the
/// sheet. The program and the tool are made up, and no window is on screen.
@MainActor
final class KeptGroupHandTests: XCTestCase {
    private typealias Rig = LabHandRig

    /// A group with n0, n1, n2 below it, at 1000, 1004, 1008.
    private func rig(_ options: [KeptBelow], allowed: Bool = true, _ values: [Int32] = [5, 6, 7]) async -> (Rig, KeptID, [KeptID]) {
        let rig = Rig()
        await rig.open(allowed: allowed)
        let ids = rig.rows(values), group = rig.kept.newGroup(Set(ids))
        rig.end()
        XCTAssertNotNil(group)
        for option in options { rig.kept.setBelow([group ?? ids[0]], option, true); rig.end() }
        return (rig, group ?? ids[0], ids)
    }
    private func press(_ rig: Rig, _ id: KeptID) async {
        rig.kept.switchHold([id])
        await rig.serve()
    }
    private func held(_ rig: Rig) -> Set<UInt64> { Set(rig.held.values.map(\.address)) }
    private func hold(_ rig: Rig, _ id: KeptID) async {
        rig.kept.hold([id], .still)
        await rig.serve()
    }

    // MARK: holding

    func testTheBoxOfAGroupIsThereWithOneOfTheFirstTwoAndHasThreeStates() async {
        let (rig, group, ids) = await rig([])
        XCTAssertNil(rig.kept.holdContent(group))
        rig.kept.setBelow([group], .changes, true)
        rig.kept.setBelow([group], .hides, true)
        XCTAssertNil(rig.kept.holdContent(group))
        rig.kept.setBelow([group], .hides, false)
        rig.kept.setBelow([group], .holds, true)
        XCTAssertEqual(rig.kept.holdContent(group).map { [$0.way != nil, $0.isPart, $0.isOn] }, [false, false, true])
        await hold(rig, ids[1])
        XCTAssertEqual(rig.kept.holdContent(group).map { [$0.way != nil, $0.isPart, $0.isOn] }, [false, true, true])
        XCTAssertEqual(rig.kept.holdContent(group)?.hint, "1 of 3 rows below are held")
        await press(rig, group)
        XCTAssertEqual(rig.kept.holdContent(group).map { [$0.way != nil, $0.isPart, $0.isOn] }, [true, false, true])
        XCTAssertEqual(held(rig), [0x1000, 0x1004, 0x1008])
        XCTAssertTrue(rig.kept.spoken(group).contains("3 of 3 rows below are held"), rig.kept.spoken(group))
    }

    func testEachOfTheFirstTwoAlone() async {
        let (one, group, ids) = await rig([.holds])
        await press(one, group)
        XCTAssertEqual(held(one).count, 3)
        await press(one, group)
        XCTAssertEqual(held(one).count, 3, "letting go does not go down")
        XCTAssertEqual(one.kept.problem, "\u{201C}Let Go With This One\u{201D} is off under Rows Below of this group.")
        one.kept.setBelow([group], .letsGo, true)
        await press(one, group)
        XCTAssertEqual(held(one), [])
        XCTAssertNil(one.kept.problem)

        one.kept.setBelow([group], .holds, false)
        await press(one, group)
        XCTAssertEqual(held(one), [])
        XCTAssertEqual(one.kept.problem, "\u{201C}Hold With This One\u{201D} is off under Rows Below of this group.")
        await hold(one, ids[0])
        await press(one, group)
        XCTAssertEqual(held(one), [], "a dash lets go where holding does not go down")
    }

    func testARowWithAValueIsHeldFirstAndLetGoLast() async {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([1, 2, 3])
        rig.kept.move([ids[1]], to: .into(ids[0]))
        rig.kept.move([ids[2]], to: .into(ids[1]))
        for option in [KeptBelow.holds, .letsGo] { rig.kept.setBelow([ids[0], ids[1]], option, true) }
        rig.kept.hold([ids[0]], .down)
        await rig.serve()
        XCTAssertEqual(rig.holds.flatMap { $0 }.map(\.address), [0x1000, 0x1004, 0x1008])
        XCTAssertEqual(rig.holds.first?.count, 1, "the row itself alone")
        let numbers = Dictionary(uniqueKeysWithValues: rig.held.map { ($0.value.address, $0.key) })
        XCTAssertEqual(rig.hand.holds[ids[0]]?.way, .down)
        XCTAssertEqual(rig.hand.holds[ids[1]]?.way, .still)
        rig.kept.hold([ids[0]], nil)
        await rig.serve()
        XCTAssertEqual(rig.letGo.flatMap { $0 }, [0x1008, 0x1004, 0x1000].compactMap { numbers[$0] })
    }

    func testEachLevelSaysItself() async {
        let (rig, group, ids) = await rig([.holds, .letsGo])
        let inner = rig.kept.newGroup([ids[1], ids[2]])
        XCTAssertEqual(rig.kept.list.parent(of: inner ?? group), group)
        await press(rig, group)
        XCTAssertEqual(held(rig), [0x1000])
        if let inner { rig.kept.setBelow([inner], .holds, true) }
        await press(rig, group)
        XCTAssertEqual(held(rig), [0x1000, 0x1004, 0x1008])
        await press(rig, group)
        XCTAssertEqual(held(rig), [0x1004, 0x1008], "the inner one does not let go with it")
    }

    func testOnlyOneQuestionAndNothingBeforeItsAnswer() async {
        let (rig, group, _) = await rig([.holds, .changes], allowed: false)
        rig.kept.switchHold([group])
        await rig.serve()
        XCTAssertEqual(rig.lab.tool.asked.count { $0 == .askToChange }, 1)
        XCTAssertTrue(rig.holds.isEmpty && rig.changes.isEmpty)
        rig.kept.change([group], to: "9")
        await rig.serve()
        XCTAssertEqual(rig.lab.tool.asked.count { $0 == .askToChange }, 1)
        await rig.lab.say(.mayChange(.yes))
        await rig.serve()
        XCTAssertEqual(rig.lab.tool.asked.count { $0 == .askToChange }, 1)
        XCTAssertFalse(rig.holds.isEmpty && rig.changes.isEmpty)
    }

    func testWhatCannotBeHeldIsLeftAndCountedOnce() async {
        let (rig, group, _) = await rig([.holds])
        rig.kept.add([KeptTableRig.row("nothing there", 0x9000, .int32), KeptTableRig.row("nor there", 0x9100, .int32)], at: .into(group))
        await press(rig, group)
        XCTAssertEqual(held(rig), [0x1000, 0x1004, 0x1008])
        XCTAssertEqual(rig.kept.problem, "2 of 5 rows below cannot be held now and were left as they were.")
        XCTAssertEqual(rig.kept.holdContent(group)?.way, .still, "all that can be held are")
    }

    func testMoreThanTheLimitAreCounted() async {
        let (rig, group, _) = await rig([.holds], Array(0..<102))
        await press(rig, group)
        XCTAssertEqual(rig.held.count, MemoryHold.most)
        XCTAssertEqual(rig.kept.problem, "2 of 102 rows below cannot be held now and were left as they were.")
    }

    func testAnAnswerAfterTheProgramWentChangesNothing() async {
        let (rig, group, _) = await rig([.holds, .letsGo, .hides])
        rig.kept.switchHold([group])
        await rig.serve(1)
        await rig.lab.say(.over(MemoryOver(.ended, "The program has ended.")))
        rig.gone()
        await rig.serve()
        XCTAssertTrue(rig.hand.holds.isEmpty)
        XCTAssertEqual(rig.kept.holdContent(group)?.way, nil)
        XCTAssertFalse(rig.kept.list.isOpen(group))
        XCTAssertEqual(rig.kept.list.children(of: group).count, 3)
    }

    // MARK: values

    func testANewValueGoesDownInEachTypeAndOneUndoBringsEachOldOne() async {
        let (rig, group, ids) = await rig([.changes])
        let byte = rig.kept.add([KeptTableRig.row("byte", 0x2000, .uint8)], at: .into(group))
        rig.end()
        rig.memory[0x2000] = [9]
        rig.kept.change([group], to: "300")
        await rig.serve()
        XCTAssertEqual(ids.map { rig.value($0) }, [300, 300, 300])
        XCTAssertEqual(rig.memory[0x2000], [9])
        XCTAssertEqual(byte.count, 1)
        XCTAssertEqual(rig.kept.problem, "3 of 4 changed. The number is outside what this kind can hold.")
        rig.undo.undo()
        await rig.serve()
        XCTAssertEqual(ids.map { rig.value($0) }, [5, 6, 7])
        rig.undo.redo()
        await rig.serve()
        XCTAssertEqual(ids.map { rig.value($0) }, [300, 300, 300])
    }

    func testAValueOfARowGoesDownOnlyWithTheOption() async {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([1, 2])
        rig.kept.move([ids[1]], to: .into(ids[0]))
        rig.end()
        rig.kept.change([ids[0]], to: "8")
        await rig.serve()
        XCTAssertEqual(ids.map { rig.value($0) }, [8, 2])
        rig.kept.setBelow([ids[0]], .changes, true)
        rig.end()
        rig.kept.change([ids[0]], to: "20")
        await rig.serve()
        XCTAssertEqual(ids.map { rig.value($0) }, [20, 20])
        rig.undo.undo()
        await rig.serve()
        XCTAssertEqual(ids.map { rig.value($0) }, [8, 2], "each its own, and not the one of the row above")
    }

    // MARK: hiding

    func testRowsAreHiddenWhileItIsNotHeldAndNothingIsLetGoByIt() async {
        let (rig, group, ids) = await rig([.holds, .letsGo])
        let inner = rig.kept.newGroup([ids[2]]) ?? group
        rig.kept.setOpen(inner, false)
        var told: [KeptID] = []
        rig.kept.onOpen = { told.append($0) }
        rig.kept.setBelow([group], .hides, true)
        XCTAssertFalse(rig.kept.list.isOpen(group))
        await press(rig, group)
        XCTAssertTrue(rig.kept.list.isOpen(group))
        XCTAssertEqual(told, [group])
        XCTAssertFalse(rig.kept.list.isOpen(inner), "what was closed before stays closed")
        await press(rig, group)
        XCTAssertFalse(rig.kept.list.isOpen(group))
        XCTAssertEqual(rig.kept.list.children(of: group), [ids[0], ids[1], inner], "nothing is removed")
        rig.kept.setOpen(group, true)
        rig.kept.rename([ids[0]], to: "other")
        await rig.serve()
        XCTAssertTrue(rig.kept.list.isOpen(group), "a person has opened it")
        rig.kept.setOpen(group, false)
        rig.kept.setBelow([group], .hides, false)
        XCTAssertTrue(rig.kept.list.isOpen(group), "what it has hidden comes back")
    }

    func testARowThatHidesLetsGoOfNothing() async {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([1, 2])
        rig.kept.move([ids[1]], to: .into(ids[0]))
        rig.kept.setBelow([ids[0]], .hides, true)
        await hold(rig, ids[0])
        await hold(rig, ids[1])
        XCTAssertTrue(rig.kept.list.isOpen(ids[0]))
        rig.kept.hold([ids[0]], nil)
        await rig.serve()
        XCTAssertFalse(rig.kept.list.isOpen(ids[0]))
        XCTAssertEqual(held(rig), [0x1004])
    }

    func testAValueTypedForAHeldRowDoesNotCloseItOnTheWay() async {
        let (rig, group, ids) = await rig([.holds, .hides])
        await press(rig, group)
        var told = 0
        rig.kept.onOpen = { _ in told += 1 }
        rig.kept.change([ids[0]], to: "50")
        await rig.serve()
        XCTAssertEqual(rig.value(ids[0]), 50)
        XCTAssertTrue(rig.kept.list.isOpen(group))
        XCTAssertEqual(told, 0)
    }

    // MARK: moving

    func testAHeldRowIsLetGoAtTheOldPlaceAndHeldAtTheNewOneAndBack() async throws {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([5])
        rig.memory[0x2000] = LabSessionRig.bytes(70)
        await hold(rig, ids[0])
        let first = rig.held.keys.sorted(), shift = try rig.kept.list.moving(ids[0], to: .address(0x2000), .one)
        XCTAssertTrue(rig.kept.move(shift))
        XCTAssertEqual(rig.kept.list.address(of: ids[0]), .at(0x2000))
        rig.end()
        await rig.serve()
        XCTAssertEqual(rig.letGo, [first])
        XCTAssertEqual(rig.held.values.map(\.address), [0x2000])
        XCTAssertEqual(rig.held.values.map(\.bytes), [LabSessionRig.bytes(70)], "with what lies there")
        XCTAssertTrue(rig.changes.isEmpty)
        rig.undo.undo()
        await rig.serve()
        XCTAssertEqual(rig.held.values.map(\.address), [0x1000])
        XCTAssertEqual(rig.held.values.map(\.bytes), [LabSessionRig.bytes(5)])
    }

    func testARowMovedToWhereNothingIsIsNoLongerHeldAndSaysSo() async throws {
        let rig = Rig()
        await rig.open()
        let ids = rig.rows([5])
        await hold(rig, ids[0])
        XCTAssertTrue(rig.kept.move(try rig.kept.list.moving(ids[0], to: .address(0x2000), .one)))
        await rig.serve()
        XCTAssertEqual(held(rig), [])
        XCTAssertTrue(rig.hand.holds.isEmpty)
        XCTAssertNotNil(rig.kept.problem)
        XCTAssertEqual(rig.kept.holdContent(ids[0])?.isLost, true)
    }

    // MARK: table, menu and sheet

    private func pane(_ rig: Rig, width: CGFloat = 700) -> (KeptTablePane, NSWindow) {
        let pane = KeptTablePane(model: rig.kept)
        pane.isSeen = { _ in false }
        pane.frame = NSRect(x: 0, y: 0, width: width, height: 260)
        let window = NSWindow(contentRect: pane.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        pane.layoutSubtreeIfNeeded()
        addTeardownBlock { @MainActor in window.contentView = nil }
        return (pane, window)
    }
    private func menu(_ pane: KeptTablePane, _ id: KeptID) throws -> NSMenu { pane.controller.menu(at: try XCTUnwrap(pane.controller.shown.firstIndex(of: id))) }

    func testTheMenuTicksTheFourAndIsGreyWithoutRowsBelow() async throws {
        let (rig, group, ids) = await rig([]), (pane, _) = pane(rig)
        let titles = ["Hold With This One", "Let Go With This One", "New Value Goes to Them Too", "Hidden While This One Is Not Held"]
        for (n, option) in KeptBelow.all.enumerated() {
            let below = try XCTUnwrap(try menu(pane, group).items.first { $0.title == "Rows Below" }?.submenu)
            XCTAssertEqual(below.items.map(\.title), titles)
            XCTAssertEqual(below.items.map(\.state), (0..<4).map { $0 < n ? .on : .off })
            (below.items[n] as? ProcessMenuItem)?.press()
            XCTAssertEqual(rig.kept.list[group]?.below.contains(option), true)
        }
        let lone = rig.kept.add([KeptTableRig.row("lone", 0x1010, .int32)])
        let item = try XCTUnwrap(try menu(pane, try XCTUnwrap(lone.first)).items.first { $0.title == "Rows Below" })
        XCTAssertFalse(item.isEnabled)
        XCTAssertEqual(item.toolTip, "No rows are below this one")
        XCTAssertEqual(ids.count, 3)
    }

    func testTheTableOpensAndClosesAndTheBoxHasADash() async throws {
        let (rig, group, ids) = await rig([.holds, .letsGo, .hides]), (pane, _) = pane(rig), table = pane.controller
        XCTAssertEqual(table.shown, [group])
        await hold(rig, ids[0])
        XCTAssertEqual(table.shown, [group] + ids)
        func box(_ row: Int) throws -> NSButton {
            let cell = try XCTUnwrap(table.outline.tableColumns.indices.lazy.compactMap { table.outline.view(atColumn: $0, row: row, makeIfNecessary: true) as? KeptHoldCell }.first)
            return try XCTUnwrap(cell.subviews.compactMap { $0 as? NSButton }.first)
        }
        XCTAssertEqual(try box(0).state, .mixed)
        try box(0).performClick(nil)
        await rig.serve()
        XCTAssertEqual(held(rig).count, 3)
        XCTAssertEqual(try box(0).state, .on)
        try box(0).performClick(nil)
        await rig.serve()
        XCTAssertEqual(table.shown, [group])
        XCTAssertEqual(try box(0).state, .off)
        table.outline.expandItem(table.outline.item(atRow: 0))
        XCTAssertEqual(table.shown, [group] + ids)
        XCTAssertTrue(rig.kept.list.isOpen(group))
    }

    /// Not async: XCTest ends the process when such a row moves the keys into a field.
    func testTheSheetSaysHowManyMoveAndByHowMuchAndIsOneStep() throws {
        let rig = Rig()
        let ids = rig.rows([5, 6, 7]), (pane, window) = pane(rig)
        var sheet: KeptMoveWindow?
        pane.controller.present = { new, over in
            XCTAssertTrue(over === window)
            sheet = new as? KeptMoveWindow
        }
        pane.controller.outline.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)
        let menu = try menu(pane, ids[1]), item = try XCTUnwrap(menu.items.first { $0.title == KeptMoveWindow.item } as? ProcessMenuItem)
        XCTAssertTrue(item.isEnabled)
        item.press()
        let open = try XCTUnwrap(sheet)
        func type(_ text: String) {
            open.address.stringValue = text
            open.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: open.address))
        }
        XCTAssertEqual(open.address.stringValue, "1004")
        XCTAssertEqual(open.outcome.stringValue, "It is at this address already.")
        type("2004")
        XCTAssertEqual(open.outcome.stringValue, "1 row moves by +1000.")
        open.ways[1].performClick(nil)
        XCTAssertEqual(open.ways.map(\.state), [.off, .on, .off])
        XCTAssertEqual(open.outcome.stringValue, "2 rows move by +1000.")
        open.ways[2].performClick(nil)
        XCTAssertEqual(open.outcome.stringValue, "3 rows move by +1000.")
        type("nothing")
        let acts = rig.kept.list.acts
        open.take()
        XCTAssertEqual(rig.kept.list.acts, acts)
        XCTAssertFalse(open.outcome.stringValue.isEmpty)
        open.ways[1].performClick(nil)
        type("0")
        XCTAssertEqual(open.outcome.stringValue, "\u{201C}n0\u{201D} would be outside of all possible addresses, so nothing moves.")
        open.take()
        XCTAssertEqual(rig.kept.list.acts, acts)
        type("2004")
        open.take()
        rig.end()
        XCTAssertEqual(ids.map { rig.kept.list.address(of: $0) }, [.at(0x2000), .at(0x2004), .at(0x1008)])
        XCTAssertEqual(rig.kept.list.acts, acts + 1)
        rig.undo.undo()
        XCTAssertEqual(ids.map { rig.kept.list.address(of: $0) }, [.at(0x1000), .at(0x1004), .at(0x1008)])
        let lone = KeptMoveWindow(ids[0], chosen: [ids[0]], in: rig.kept)
        XCTAssertEqual(lone.ways.map(\.isEnabled), [true, false, true])
        let buttons = (lone.contentView?.subviews ?? []).compactMap { $0 as? NSButton }
        XCTAssertEqual(buttons.first { $0.keyEquivalent == "\u{1B}" }?.title, "Cancel")
        XCTAssertEqual(buttons.first { $0.keyEquivalent == "\r" }?.title, "OK")
    }

    func testTheSheetIsOnlyForARowWithAFixedPlace() async throws {
        let (rig, group, ids) = await rig([]), next = rig.kept.add([KeptContent(name: "next", data: KeptData(place: .afterParent(PlaceDistance(4)), kind: .int32))], at: .into(ids[0]))
        let (pane, _) = pane(rig)
        for id in [group, next.first ?? group] {
            let item = try XCTUnwrap(try menu(pane, id).items.first { $0.title == KeptMoveWindow.item })
            XCTAssertFalse(item.isEnabled)
            XCTAssertEqual(item.toolTip, KeptMoveWindow.notFixed)
        }
    }

    // MARK: pictures

    func testPicturesForTheReport() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            NSApplication.shared.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            func keep(_ view: NSView, _ what: String) throws {
                view.appearance = NSApp?.appearance
                view.layoutSubtreeIfNeeded()
                let size = view.bounds.size
                let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4,
                    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                view.cacheDisplay(in: view.bounds, to: picture)
                let whole = NSImage(size: size, flipped: false) { rect in
                    NSColor.windowBackgroundColor.setFill()
                    rect.fill()
                    return picture.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
                }
                var bytes: Data?
                view.effectiveAppearance.performAsCurrentDrawingAppearance { bytes = whole.tiffRepresentation }
                try bytes.flatMap { NSBitmapImageRep(data: $0) }?.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(what)-\(isDark ? "dark" : "light").png"))
            }
            for width in [CGFloat(860), 560] {
                let rig = Rig()
                await rig.open()
                for n in 0..<3 {
                    let ids = rig.rows([5, 6], at: 0x1000 + UInt64(n) * 0x100), group = rig.kept.newGroup(Set(ids)) ?? ids[0]
                    rig.kept.rename([group], to: ["All held", "Some held", "None held"][n])
                    rig.kept.setBelow([group], .holds, true)
                    if n == 0 { await press(rig, group) } else if n == 1 { await hold(rig, ids[0]) }
                }
                try keep(pane(rig, width: width).0, "list-\(Int(width))")
            }
            let rig = Rig()
            await rig.open()
            let ids = rig.rows([5, 6, 7])
            let sheet = KeptMoveWindow(ids[0], chosen: Set(ids), in: rig.kept)
            sheet.address.stringValue = "2A20"
            sheet.ways[1].performClick(nil)
            try keep(try XCTUnwrap(sheet.contentView), "sheet")
            sheet.address.stringValue = "FFFFFFFFFFFFFFFF"
            sheet.ways[2].performClick(nil)
            try keep(try XCTUnwrap(sheet.contentView), "sheet-fault")
        }
    }
}
