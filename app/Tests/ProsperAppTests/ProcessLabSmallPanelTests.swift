import AppKit
import Carbon
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp
@testable import ProsperShortcuts

/// #3468: the small panel over a made-up program, in a window that is never on screen.
@MainActor
final class ProcessLabSmallPanelTests: XCTestCase {
    private typealias Rig = LabKeysRig
    private static let english = Locale(identifier: "en_US")

    private func model(_ s: Rig, isVisible: Bool = true) -> ProcessLabSmallPanelModel {
        let model = ProcessLabSmallPanelModel(s.rig.session, s.rig.kept, s.hotkeys)
        model.isVisible = isVisible
        model.show(0..<1_000)
        addTeardownBlock { @MainActor in model.stop() }
        return model
    }
    /// As the reading of the list does it.
    private func read(_ s: Rig) {
        let reads = s.rig.kept.list.reads(for: s.rig.kept.list.shown.map(\.id)), memory = s.rig.memory
        s.rig.kept.edit { $0.take(reads.pieces.map { memory[$0.address] }, for: reads) }
        s.rig.kept.show()
    }
    private func names(_ model: ProcessLabSmallPanelModel) -> [String] { model.lines.map { $0.id.isHeading ? "# " + $0.heading : model.row($0.id.row)?.name ?? "?" } }

    // MARK: which rows

    func testOnlyTickedRowsInTheOrderOfTheList() throws {
        let s = Rig(), kept = s.rig.kept, ids = s.rig.rows([1, 2, 3, 4, 5]), model = model(s)
        XCTAssertEqual(model.lines, [])
        kept.setInPanel([ids[4], ids[0], ids[2]], true)
        XCTAssertEqual(names(model), ["n0", "n2", "n4"])
        kept.click(.name)
        kept.click(.name)
        kept.setFilter("n0")
        XCTAssertEqual(names(model), ["n0", "n2", "n4"], "sort and filter are the table's")
        kept.setFilter("")
        let group = try XCTUnwrap(kept.newGroup([ids[1], ids[2]]))
        kept.rename([group], to: "Player")
        XCTAssertEqual(names(model), ["n0", "# Player", "n2", "n4"])
        XCTAssertEqual(model.lines.map(\.isInside), [false, false, true, false])
        kept.setOpen(group, false)
        kept.setInPanel(kept.panelRows([group]), true)
        XCTAssertEqual(names(model), ["n0", "# Player", "n1", "n2", "n4"], "a closed group too")
        kept.delete([ids[0]])
        XCTAssertEqual(names(model), ["# Player", "n1", "n2", "n4"])
    }

    func testTheMenuOfARowTicksIt() throws {
        let s = Rig(), kept = s.rig.kept, ids = s.rig.rows([1, 2]), pane = KeptTablePane(model: kept)
        pane.frame = NSRect(x: 0, y: 0, width: 700, height: 200)
        pane.layoutSubtreeIfNeeded()
        func item() throws -> NSMenuItem { try XCTUnwrap(pane.controller.menu(at: 0).items.first { $0.title == ProcessLabSmallPanel.tick }) }
        XCTAssertTrue(try item().isEnabled && item().state == .off)
        let titles = pane.controller.menu(at: 0).items.map(\.title), name = try XCTUnwrap(titles.firstIndex(of: "Name This Address\u{2026}"))
        XCTAssertEqual(titles[..<name].suffix(2), [ProcessLabSmallPanel.tick, "Find Ways to This Address\u{2026}"])
        XCTAssertEqual(titles[name...].dropFirst().filter { !$0.isEmpty }, ["Used By\u{2026}", "Copy", "Paste", "Delete"], "the last ones about the address")
        kept.setInPanel([ids[0]], true)
        XCTAssertEqual(try item().state, .on)
        XCTAssertEqual(kept.list[ids[1]]?.isInPanel, false)
        let act = try XCTUnwrap(item() as? ProcessMenuItem)
        _ = act.target?.perform(act.action)
        XCTAssertEqual(kept.list[ids[0]]?.isInPanel, false)
    }

    // MARK: the file

    func testTheTickIsSavedWithTheList() throws {
        var list = KeptList()
        let ids = try list.add([KeptTableRig.row("a", 0x1000), KeptTableRig.row("b", 0x2000)])
        let plain = try KeptFile(list).written()
        XCTAssertFalse(String(decoding: plain, as: UTF8.self).contains("panel"))
        try list.setInPanel([ids[0]], true)
        XCTAssertEqual(list.undoAct, KeptAct(kind: .panel, rows: 1))
        let bytes = try KeptFile(list).written(), back = try KeptFile(reading: bytes)
        XCTAssertEqual(back.lines.map(\.content.isInPanel), [true, false])
        XCTAssertEqual(try back.written(), bytes)
        XCTAssertTrue(String(decoding: bytes, as: UTF8.self).contains(#""version": 1"#), "older ones still read it")
        // Something else than a yes stays a field nobody knows.
        let odd = String(decoding: bytes, as: UTF8.self).replacing(#""panel": true"#, with: #""panel": "x""#)
        let other = try KeptFile(reading: Array(odd.utf8))
        XCTAssertEqual(other.lines.map(\.content.isInPanel), [false, false])
        XCTAssertTrue(String(decoding: try other.written(), as: UTF8.self).contains(#""panel": "x""#))
        // A list that is added brings its ticks when its rows are the ones wanted.
        var mine = KeptList()
        try mine.add([KeptTableRig.row("a", 0x1000)])
        try mine.merge(mine.merged(with: back), .theirs)
        XCTAssertEqual(mine.shown.map { mine[$0.id]?.isInPanel }, [true, false])
        guard case .done = list.undo() else { return XCTFail("no undo") }
        XCTAssertEqual(list[ids[0]]?.isInPanel, false)
    }

    // MARK: changing

    func testNothingIsHeldWithoutTheYes() async {
        let s = Rig(), id = s.rig.rows([5])[0], model = model(s)
        s.rig.kept.setInPanel([id], true)
        s.rig.end()
        XCTAssertEqual(model.missing, "No program is open.")
        await s.open(allowed: false)
        read(s)
        XCTAssertEqual(model.missing, ProcessLabSmallPanelModel.notAllowed)
        XCTAssertTrue(model.row(id).map { !$0.canHold && !$0.canSet && $0.isRead && $0.value == "5" } == true)
        model.switchHold(id)
        model.type(id, "9")
        XCTAssertFalse(model.set(id))
        XCTAssertEqual(s.rig.session.changing, .no, "nobody is asked by a switch")
        XCTAssertEqual(s.rig.hand.pressed, [])
        await s.rig.allow()
        read(s)
        XCTAssertNil(model.missing)
        model.switchHold(id)
        await s.rig.serve()
        XCTAssertEqual(s.rig.held.count, 1)
        XCTAssertEqual(model.rows[id]?.hold.way, .still)
        model.switchHold(id)
        await s.rig.serve()
        XCTAssertEqual(s.rig.held.count, 0)
        XCTAssertNil(model.rows[id]?.hold.way)
        XCTAssertTrue(model.set(id), "what was typed is still there")
        await s.rig.serve()
        XCTAssertEqual(s.rig.value(id), 9)
    }

    func testAFieldTakesOnlyWhatTheRowCanHold() async throws {
        let s = Rig(), id = try XCTUnwrap(s.byte(5)), model = model(s)
        s.rig.kept.setInPanel([id], true)
        s.rig.end()
        await s.open()
        XCTAssertEqual(model.row(id)?.canSet, false, "not read yet")
        read(s)
        for wrong in ["300", "-1", "x"] {
            model.type(id, wrong)
            XCTAssertFalse(model.set(id), wrong)
            XCTAssertTrue(model.fault != nil && model.drafts[id] == wrong, wrong)
        }
        await s.rig.serve()
        XCTAssertEqual(s.rig.changes.count, 0)
        model.type(id, "7")
        XCTAssertNil(model.fault)
        XCTAssertTrue(model.set(id))
        XCTAssertNil(model.drafts[id])
        await s.rig.serve()
        XCTAssertEqual(s.rig.memory[0x2000], [7])
        model.type(id, "8")
        s.rig.kept.setInPanel([id], false)
        XCTAssertNil(model.drafts[id], "a row that went takes its text along")
    }

    func testAnUnreadableRowCanOnlyBeLetGo() async {
        let s = Rig(), id = s.rig.rows([5])[0], model = model(s)
        s.rig.kept.setInPanel([id], true)
        s.rig.end()
        await s.open()
        read(s)
        model.switchHold(id)
        await s.rig.serve()
        s.rig.memory = [:]
        read(s)
        XCTAssertTrue(model.row(id).map { $0.canHold && !$0.canSet && !$0.isRead } == true)
        model.switchHold(id)
        await s.rig.serve()
        XCTAssertEqual(model.row(id)?.canHold, false)
    }

    func testTheKeysOfARowStandBesideIt() {
        let s = Rig(), id = s.rig.rows([5])[0], model = model(s)
        s.rig.kept.setInPanel([id], true)
        XCTAssertEqual(model.rows[id]?.keys, "")
        let line = s.add(.row(id), .set, KeyCombo(keyCode: UInt32(kVK_ANSI_K), carbonModifiers: UInt32(optionKey), display: "\u{2325}K"), "9")
        XCTAssertEqual(model.rows[id]?.keys, "\u{2325}K")
        XCTAssertEqual(model.rows[id]?.keysHint, "\u{2325}K: Set To 9")
        s.hotkeys.change(line, in: .row(id)) { $0.isOn = false }
        XCTAssertEqual(model.rows[id]?.keys, "")
    }

    // MARK: reading

    func testOnlySeenRowsAreReadAndNoneWhileHidden() async throws {
        let s = Rig(), kept = s.rig.kept, ids = s.rig.rows(Array(0..<40)), source = KeptTableFakeSource(), model = model(s, isVisible: false)
        kept.setInPanel(Set(ids), true)
        kept.setTarget(source)
        addTeardownBlock { @MainActor in kept.setTarget(nil) }
        XCTAssertFalse(kept.isReading, "hidden")
        XCTAssertEqual(model.lines, [], "and nothing is worked out")
        model.show(68..<136)
        XCTAssertFalse(kept.isReading)
        model.isVisible = true
        XCTAssertTrue(kept.isReading, "the table is not on screen, the panel is")
        let end = ContinuousClock.now + .seconds(30)
        while source.asked.isEmpty, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(source.asked.first?.map(\.address), [0x1008, 0x100C], "the third and the fourth")
        model.isVisible = false
        while kept.isReading, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertFalse(kept.isReading)
    }

    // MARK: the panel

    private struct Stage { let rig: LabSessionRig, model: ProcessLabModel, lab: ProcessLabWindow }
    private func lab() -> Stage {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), model = ProcessLabModel(session: rig.session, picker: LabRig().picker, kept: KeptTableModel(locale: Self.english),
                                                           icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil })
        let lab = ProcessLabWindow { model }, make = lab.makeSmall
        (lab.present, lab.rememberFrame, lab.isCovered, lab.quitting) = ({ _ in }, { _ in }, { _ in false }, NotificationCenter())
        lab.makeSmall = {
            let small = make($0)
            (small.present, small.rememberFrame, small.isCovered) = ({ _ in }, { _ in }, { _ in false })
            return small
        }
        lab.show()
        addTeardownBlock { @MainActor in lab.close() }
        return Stage(rig: rig, model: model, lab: lab)
    }

    func testItGoesWithTheProgram() async throws {
        let s = lab()
        s.model.run(.smallPanel)
        let first = try XCTUnwrap(s.lab.small)
        s.model.run(.smallPanel)
        XCTAssertTrue(s.lab.small === first, "one at a time")
        await s.rig.open()
        XCTAssertTrue(s.lab.small === first, "the first program takes nothing away")
        s.rig.session.close()
        XCTAssertTrue(s.lab.small == nil && first.window == nil, "closed")

        await s.rig.open()
        s.model.run(.smallPanel)
        await s.rig.say(.over(MemoryOver(.ended, "The program has ended.")))
        XCTAssertEqual(s.rig.session.state, .over)
        XCTAssertEqual(s.lab.small?.model.missing, "The program has ended.")
        s.rig.session.open(LabSessionRig.program(8))
        XCTAssertNotNil(s.lab.small, "the same one, started again")
        await s.rig.say(.over(MemoryOver(.ended, "The program has ended.")))
        s.rig.session.open(LabSessionRig.program(9, "/opt/example/other", bundleID: nil, name: "other"))
        XCTAssertNil(s.lab.small, "another one")

        s.model.run(.smallPanel)
        XCTAssertNotNil(s.lab.small)
        s.lab.close()
        XCTAssertNil(s.lab.small, "with the window of Process Lab")
    }

    private func panel(_ s: Rig, size: NSSize? = nil, isCovered: @escaping () -> Bool = { false }) async throws -> (panel: ProcessLabSmallPanel, window: NSPanel) {
        _ = ThemeStore.shared
        let panel = ProcessLabSmallPanel(ProcessLabSmallPanelModel(s.rig.session, s.rig.kept, s.hotkeys))
        (panel.present, panel.rememberFrame, panel.isCovered) = ({ _ in }, { _ in }, { _ in isCovered() })
        panel.show()
        addTeardownBlock { @MainActor in panel.close() }
        let window = try XCTUnwrap(panel.window)
        window.setContentSize(size ?? ProcessLabSmallPanelView.usualSize(scale: ThemeRuntime.scale))
        await draw(window, s)
        return (panel, window)
    }
    private func draw(_ window: NSWindow, _ s: Rig) async {
        for _ in 0..<8 {
            window.contentView?.layoutSubtreeIfNeeded()
            await s.rig.lab.settle()
        }
    }
    private static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
    private func fields(_ window: NSWindow) -> [NSTextField] { Self.views(NSTextField.self, in: window.contentView).filter { $0.accessibilityLabel()?.hasPrefix("New value of") == true } }

    func testItFloatsAndLeavesTheKeysWhereTheyAre() async throws {
        let s = Rig(), id = s.rig.rows([5])[0]
        s.rig.kept.setInPanel([id], true)
        let (_, window) = try await panel(s)
        XCTAssertTrue(window.becomesKeyOnlyIfNeeded && window.styleMask.contains(.nonactivatingPanel) && !window.canBecomeMain)
        XCTAssertEqual(window.contentView?.needsPanelToBecomeKey, false)
        XCTAssertEqual(window.contentView?.acceptsFirstMouse(for: nil), true)
        XCTAssertTrue(window.level == .floating && window.collectionBehavior.isSuperset(of: [.canJoinAllSpaces, .fullScreenAuxiliary]))
        XCTAssertTrue(window.isExcludedFromWindowsMenu && !window.hidesOnDeactivate && !window.isRestorable && window.isMovable)
        XCTAssertEqual(window.title, "Small Panel")
        // What shows it cannot run here: it would come on screen.
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/ProcessLab/ProcessLabSmallPanel.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        XCTAssertTrue(text.contains("{ $0.orderFrontRegardless() }"))
        for word in ["makeKey", "activate(", "DockPolicy"] { XCTAssertFalse(text.contains(word), word) }
    }

    func testTheLinesAreDrawnAndGreyWithoutTheYes() async throws {
        let s = Rig(), ids = s.rig.rows(Array(0..<40))
        s.rig.kept.setInPanel(Set(ids), true)
        s.rig.end()
        await s.open(allowed: false)
        read(s)
        let (panel, window) = try await panel(s)
        XCTAssertEqual(panel.model.lines.count, 40)
        XCTAssertTrue((1..<20).contains(panel.model.rows.count), "only what is on screen: \(panel.model.rows.count)")
        XCTAssertTrue(!fields(window).isEmpty && fields(window).allSatisfy { !$0.isEnabled })
        await s.rig.allow()
        read(s)
        await draw(window, s)
        let field = try XCTUnwrap(fields(window).first)
        XCTAssertTrue(field.isEnabled)
        XCTAssertTrue(field.needsPanelToBecomeKey, "a click on it takes the keys")
        field.stringValue = "77"
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        XCTAssertEqual(panel.model.drafts[ids[0]], "77")
        panel.close()
        XCTAssertFalse(s.rig.kept.isReading)
        XCTAssertNil(s.rig.kept.onPanel)
    }

    /// In the smallest panel, at each text size: no field is cut at the side.
    func testItFitsAtEachTextSize() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [0.85, 1, 1.15] {
            ThemeRuntime.scale = size
            let s = try await five(), (_, window) = try await panel(s, size: ProcessLabSmallPanelView.smallestSize(scale: size))
            // A line that the smaller panel left below its edge is not laid out again until it is seen.
            let page = window.contentView?.bounds ?? .zero
            let all = fields(window).map { $0.convert($0.bounds, to: window.contentView) }.filter { $0.intersects(NSRect(x: 0, y: 0, width: 10_000, height: page.height)) }
            XCTAssertFalse(all.isEmpty)
            for frame in all { XCTAssertTrue(frame.minX > 0 && frame.maxX <= page.width, "\(size): \(frame) in \(page)") }
        }
    }

    /// Five rows, two of them in a group, one held, one that cannot be read.
    private func five(allowed: Bool = true) async throws -> Rig {
        let s = Rig(), ids = s.rig.rows([100, 1_234_567, 42, 7, 0]), kept = s.rig.kept
        for (id, name) in zip(ids, ["Health", "Gold", "Arrows with a rather long name", "Level", "Speed"]) { kept.rename([id], to: name) }
        kept.setInPanel(Set(ids), true)
        let group = try XCTUnwrap(kept.newGroup([ids[1], ids[2]]))
        kept.rename([group], to: "Bag")
        s.add(.row(ids[0]), .switchHold, KeyCombo(keyCode: UInt32(kVK_ANSI_K), carbonModifiers: UInt32(optionKey), display: "\u{2325}K"))
        s.rig.end()
        await s.open(allowed: allowed)
        read(s)
        if allowed {
            kept.hold([ids[0]], .still)
            await s.rig.serve()
        }
        s.rig.memory[0x1010] = nil
        read(s)
        return s
    }

    /// For the eye.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance, ThemeRuntime.scale)
        defer { (ThemeRuntime.palette, ThemeRuntime.scale) = (saved.0, saved.2); NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            for size in [1, 1.15] {
                for allowed in [true, false] {
                    ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
                    ThemeRuntime.scale = size
                    let look = NSAppearance(named: isDark ? .darkAqua : .aqua)
                    NSApp?.appearance = look
                    let s = try await five(allowed: allowed), usual = ProcessLabSmallPanelView.usualSize(scale: size)
                    // The light ones as narrow as it goes.
                    let (_, window) = try await panel(s, size: NSSize(width: isDark ? usual.width : ProcessLabSmallPanelView.smallestSize(scale: size).width, height: usual.height))
                    window.appearance = look
                    await draw(window, s)
                    let page = try XCTUnwrap(window.contentView), picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
                    page.cacheDisplay(in: page.bounds, to: picture)
                    let png = try XCTUnwrap(picture.representation(using: .png, properties: [:]))
                    try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("panel-\(isDark ? "dark" : "light")-\(size)-\(allowed ? "yes" : "no").png"))
                }
            }
        }
    }
}
