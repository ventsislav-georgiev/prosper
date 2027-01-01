import AppKit
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3453: the window of structures and its tree, in a window that is never on screen.
@MainActor
final class ProcessLabStructuresViewTests: XCTestCase {
    private typealias Rig = LabStructuresRig
    private static let a = Rig.first, b = Rig.first + 0x1000, c = Rig.first + 0x2000, d = Rig.first + 0x3000

    private struct Stage {
        let rig: Rig, held: ProcessLabStructuresWindow, window: NSWindow, pane: ProcessLabStructuresPane
        final class Hands { var isCovered = false, isKey = true }
        let hands: Hands
    }
    private static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
    private func draw(_ window: NSWindow, _ rig: Rig) async {
        for _ in 0..<6 {
            window.contentView?.layoutSubtreeIfNeeded()
            await rig.feed()
        }
    }
    private func stage(_ rig: Rig, size: NSSize? = nil) async throws -> Stage {
        _ = ThemeStore.shared
        let hands = Stage.Hands(), held = ProcessLabStructuresWindow(rig.model)
        (held.present, held.rememberFrame, held.isCovered, held.isKey) = ({ _ in }, { _ in }, { _ in hands.isCovered }, { _ in hands.isKey })
        held.show()
        let window = try XCTUnwrap(held.window)
        addTeardownBlock { @MainActor in held.end() }
        window.setContentSize(size ?? ProcessLabStructuresView.usualSize(scale: ThemeRuntime.scale))
        await draw(window, rig)
        return Stage(rig: rig, held: held, window: window, pane: try XCTUnwrap(Self.views(ProcessLabStructuresPane.self, in: window.contentView).first), hands: hands)
    }
    /// Two groups of two; `ones`: the first address alone.
    private func filled(ones: Bool = false) async throws -> Rig {
        let rig = Rig(), all = ones ? [Self.a] : [Self.a, Self.b, Self.c, Self.d]
        for (at, address) in all.enumerated() {
            rig.put([UInt8](repeating: 0, count: 64), at: address)
            rig.put(Self.a + 0x8000 + UInt64(at * 0x100), at: address)
            rig.put(Int32(100), at: address + 8)
            rig.put(Int32(at < 2 ? 1 : 2), at: address + 12)
            rig.put((Float(at) * 1.5).bitPattern, at: address + 16)
            rig.put(Array("Otter \(at)".utf8), at: address + 24)
            rig.put([UInt8](repeating: 0, count: 256), at: Self.a + 0x8000 + UInt64(at * 0x100))
            rig.put(Int32(at + 5), at: Self.a + 0x8000 + UInt64(at * 0x100))
        }
        let fields: [StructureField] = [.init(offset: 0, name: "next", type: .pointer(nil)), .init(offset: 8, name: "health", type: .value(.int32)), .init(offset: 12, name: "team", type: .value(.int32)),
                                        .init(offset: 16, name: "speed", type: .value(.float)), .init(offset: 24, name: "name", type: .text(16)), .init(offset: 0x900, name: "far", type: .value(.int32))]
        try await rig.start(fields, all, groups: ones ? [] : [0, 0, 1, 1])
        rig.model.toggle(0)
        await rig.feed()
        return rig
    }

    func testTheTreeHasAColumnForEachAddressAndMakesOnlySeenRows() async throws {
        let rig = Rig()
        try await rig.start((0..<3_000).map { StructureField(offset: Int64($0 * 4), type: .value(.int32)) }, [Self.a, Self.b])
        let s = try await stage(rig)
        XCTAssertEqual(s.pane.table.numberOfRows, 3_001)
        XCTAssertLessThan(s.pane.made, 200)
        XCTAssertEqual(s.pane.table.tableColumns.map(\.headerCell.stringValue), ["Field", "100001000", "100002000"])
        rig.forgetQuestions()
        await rig.beat()
        XCTAssertLessThan(rig.questions.flatMap { $0 }.map(\.count).max() ?? .max, 1_000, "only what is on screen")
        rig.model.add([Self.c])
        await draw(s.window, rig)
        XCTAssertEqual(s.pane.table.tableColumns.count, 4)
        rig.model.remove(try XCTUnwrap(rig.model.objects.first).id)
        await draw(s.window, rig)
        XCTAssertEqual(s.pane.table.tableColumns.map(\.headerCell.stringValue), ["Field", "100002000", "100003000"])
        XCTAssertEqual(s.pane.content(3_000, 0).text, "More: the next 256 bytes")
    }

    func testTheWindowPausesClosesAndKeepsItsStructures() async throws {
        let rig = try await filled(), s = try await stage(rig)
        XCTAssertEqual(rig.beats.map(\.seconds), [0.25])
        s.hands.isKey = false
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: s.window)
        XCTAssertEqual(rig.beats.map(\.seconds), [1])
        s.hands.isCovered = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: s.window)
        XCTAssertEqual(rig.beats.count, 0)
        s.hands.isCovered = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: s.window)
        XCTAssertEqual(rig.beats.count, 1)
        XCTAssertEqual(s.window.title, "Structures")
        s.window.close()
        XCTAssertEqual(rig.beats.count, 0)
        XCTAssertTrue(s.held.window == nil)
        s.held.show()
        XCTAssertEqual(rig.model.objects.count, 4, "closed and opened again it still has them")
        s.held.end()
        XCTAssertEqual(rig.model.list.shared.count, 0)
        XCTAssertEqual(rig.beats.count, 0)
    }

    func testACellSaysItsMarkBySignAndGround() async throws {
        let rig = try await filled(), s = try await stage(rig)
        let team = try XCTUnwrap((0..<rig.model.fieldRows).first { rig.model.row($0)?.field.name == "team" }), look = ProcessTableLook(generation: 1)
        let cell = ProcessLabStructureCell()
        cell.show(s.pane.content(team, 1), look)
        XCTAssertEqual(cell.label.stringValue, "\u{25C6} 1")
        XCTAssertEqual(cell.fill, look.paint(.highlightPurple)?.fill)
        cell.show(s.pane.content(team + 1, 1), look)
        XCTAssertTrue(cell.label.stringValue.hasPrefix("\u{2260} "))
        XCTAssertEqual(cell.fill, look.paint(.highlightYellow)?.fill)
        cell.show(s.pane.content(team - 1, 1), look)
        XCTAssertEqual(cell.label.stringValue, "100")
        XCTAssertTrue(cell.fill == nil)
        for sign in ["\u{25C6}", "\u{2260}", "\u{25CF}", "??"] { XCTAssertTrue(ProcessLabStructuresView.signs.contains(sign)) }
    }

    func testKeysUndoAndTheMenuOfARow() async throws {
        let rig = try await filled(), s = try await stage(rig), rows = rig.model.fieldRows
        func key(_ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, characters: "z", charactersIgnoringModifiers: "z", isARepeat: false, keyCode: 6))
        }
        s.pane.table.selectRowIndexes([rows - 1], byExtendingSelection: false)
        s.pane.table.onDelete?()
        XCTAssertEqual(rig.model.fieldRows, rows - 1)
        XCTAssertTrue(s.window.performKeyEquivalent(with: try key(.command)))
        XCTAssertEqual(rig.model.fieldRows, rows)
        XCTAssertTrue(s.window.performKeyEquivalent(with: try key([.command, .shift])))
        XCTAssertEqual(rig.model.fieldRows, rows - 1)
        s.pane.table.selectRowIndexes([0], byExtendingSelection: false)
        XCTAssertTrue(s.pane.table.onBranchKey?(false) == true)
        XCTAssertFalse(rig.model.row(0)?.isOpen ?? true)
        XCTAssertFalse(s.pane.table.onBranchKey?(false) == true, "closed already: the key is the table's")
        let menu = try XCTUnwrap(s.pane.menu(0, 2))
        XCTAssertEqual(menu.items.first?.title, "Open")
        XCTAssertEqual(menu.items.first { $0.title == "Keep It" }?.toolTip, "Puts this field of 100002000 into the kept list")
        XCTAssertEqual(s.pane.menu(-1, 0)?.items.first?.title, "New Field\u{2026}")
    }

    func testTheBarFitsIntoTheSmallestWindowInEachTextSize() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale, rig = try await filled()
        defer { ThemeRuntime.scale = scale }
        rig.model.list = { var list = $0; if let id = list.shared.first { try? list.rename(id, to: String(repeating: "W", count: 60)) }; return list }(rig.model.list)
        rig.model.switchDifferences()
        rig.model.switchWatch()
        await rig.feed()
        for size in [0.85, 1, 1.15] {
            ThemeRuntime.scale = size
            for kind in [nil, .address, .fields([]), .ways] as [ProcessLabStructureForm.Kind?] {
                rig.model.form = kind.map { ProcessLabStructureForm(kind: $0) }
                let host = NSHostingView(rootView: Themed(keepsViews: true) { ProcessLabStructuresView(model: rig.model) })
                XCTAssertLessThanOrEqual(host.fittingSize.width, ProcessLabStructuresView.smallestSize(scale: size).width, "\(size)")
            }
        }
    }

    /// The menus of a result, of a kept row and of the bytes.
    func testTheLabOpensItFromItsMenus() async throws {
        let rig = Rig(), session = rig.lab.session
        let lab = ProcessLabModel(session: session, picker: LabRig([]).picker, kept: KeptTableModel(locale: Locale(identifier: "en_US")), icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil })
        final class Opened { var all: [([UInt64], Bool)] = [] }
        let opened = Opened()
        lab.showStructures = { opened.all.append(($0, $1)) }
        await rig.lab.open()
        await rig.lab.search(3)
        let task = lab.structure([1], adds: false)
        await rig.lab.settle()
        while case .rows(let from, let count, _, _)? = rig.lab.tool.open.first?.ask { await rig.lab.answer(LabSessionRig.rows(from..<from + count)) }
        await task?.value
        XCTAssertEqual(opened.all.first?.0, [0x1004])

        let id = try XCTUnwrap(lab.kept.add([KeptContent(data: KeptData(place: .address(0x4000), kind: .int32))]).first), table = KeptTableController(model: lab.kept)
        XCTAssertTrue(lab.kept.list[id] != nil)
        let item = try XCTUnwrap(table.menu(at: 0).items.first { $0.title == ProcessLabStructures.addTitle })
        XCTAssertTrue(NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        XCTAssertEqual(opened.all.last?.0, [0x4000])
        XCTAssertEqual(opened.all.last?.1, true)

        struct Nothing: ByteViewSource { func read(_ range: ClosedRange<UInt64>) async -> SeenBytes? { nil } }
        let bytes = ByteViewModel(span: 0x1000...0x2000, source: Nothing())
        XCTAssertFalse(ByteViewMenu.menu(bytes).items.contains { $0.title == ProcessLabStructures.showTitle }, "nil until a window shows the bytes")
        bytes.onStructure = { _ in }
        XCTAssertTrue(ByteViewMenu.menu(bytes).items.contains { $0.title == ProcessLabStructures.showTitle })
        opened.all = []
        lab.run(.structures)
        XCTAssertEqual(opened.all.map(\.0), [[]], "the item of the bar opens the window alone")
        lab.close()
    }

    /// One window, that goes with the lab.
    func testTheLabHasOneOfThemAndClosesIt() async throws {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), model = ProcessLabModel(session: rig.session, picker: LabRig([]).picker, icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil })
        let lab = ProcessLabWindow { model }
        lab.present = { _ in }
        lab.rememberFrame = { _ in }
        lab.isCovered = { _ in false }
        lab.quitting = NotificationCenter()
        var made: [ProcessLabStructuresWindow] = []
        lab.makeStructures = { model in
            let new = ProcessLabStructuresWindow(ProcessLabStructures(session: model.session, clock: ProcessLabClock(every: { _, _ in NSObject() }, once: { _, _ in NSObject() })))
            new.present = { _ in }
            new.rememberFrame = { _ in }
            made.append(new)
            return new
        }
        lab.show()
        addTeardownBlock { @MainActor in lab.close() }
        await rig.open()
        model.showStructures([0x4000], false)
        let first = try XCTUnwrap(lab.structures), window = try XCTUnwrap(first.window)
        XCTAssertEqual(first.model.objects.map(\.address), [0x4000])
        model.showStructures([0x5000], true)
        XCTAssertEqual(first.model.objects.map(\.address), [0x4000, 0x5000])
        XCTAssertEqual(made.count, 1)
        window.contentMinSize = .zero
        AppDelegate.applyThemedWindowSizing([window], scale: 1)
        XCTAssertEqual(window.contentMinSize, ProcessLabStructuresView.smallestSize(scale: 1))
        lab.close()
        XCTAssertTrue(lab.structures == nil && first.window == nil)
    }

    func testPictures() async throws {
        _ = ThemeStore.shared
        let folder = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"], before = (ThemeRuntime.palette, NSApplication.shared.appearance)
        defer { (ThemeRuntime.palette, NSApplication.shared.appearance) = before }
        for (ones, isDark) in [(true, false), (true, true), (false, false), (false, true)] {
            NSApplication.shared.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            ThemeRuntime.palette = try isDark ? before.0 : ProcessThreadsPageTests.theme("daylight")
            let rig = try await filled(ones: ones), s = try await stage(rig)
            s.window.appearance = NSApplication.shared.appearance
            s.pane.look(at: isDark ? 900 : 901)
            await draw(s.window, rig)
            rig.put(Int32(101), at: Self.a + 8)
            await rig.beat()
            await draw(s.window, rig)
            let page = try XCTUnwrap(s.window.contentView), picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
            page.cacheDisplay(in: page.bounds, to: picture)
            let png = try XCTUnwrap(picture.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 5_000)
            if let folder { try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("structures-\(ones ? "one" : "groups")-\(isDark ? "dark" : "light").png")) }
            s.held.end()
        }
    }
}
