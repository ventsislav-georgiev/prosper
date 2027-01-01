import AppKit
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3447: results of all number types, of bits and of several values, what is kept of them, and what is said before a search.
@MainActor
final class ProcessLabKindsTests: XCTestCase {
    private typealias Rig = LabSessionRig
    @MainActor private struct Stage {
        let rig: Rig, model: ProcessLabModel, lab: ProcessLabWindow, window: NSWindow
        var session: ProcessLabSession { rig.session }
        var kept: KeptList { model.kept.list }
    }
    private static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
    private func stage(_ size: NSSize? = nil) async throws -> Stage {
        _ = ThemeStore.shared
        let rig = Rig(), model = ProcessLabModel(session: rig.session, picker: LabRig([]).picker, kept: KeptTableModel(locale: Locale(identifier: "en_US")),
                                                 icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil })
        let lab = ProcessLabWindow { model }
        lab.present = { _ in }
        lab.rememberFrame = { _ in }
        lab.isCovered = { _ in false }
        lab.begin = { _, _ in }
        lab.end = { _, _ in }
        lab.quitting = NotificationCenter()
        lab.show()
        let window = try XCTUnwrap(lab.window)
        window.setContentSize(size ?? ProcessLabView.usualSize(scale: ThemeRuntime.scale))
        addTeardownBlock { @MainActor in lab.close() }
        let stage = Stage(rig: rig, model: model, lab: lab, window: window)
        await draw(stage)
        for pane in Self.views(ProcessLabHitsPane.self, in: window.contentView) { pane.isSeen = { _ in true } }
        return stage
    }
    private func draw(_ s: Stage) async {
        for _ in 0..<6 {
            s.window.contentView?.layoutSubtreeIfNeeded()
            await s.rig.settle()
        }
    }
    private func pane(_ s: Stage) throws -> ProcessLabHitsPane { try XCTUnwrap(Self.views(ProcessLabHitsPane.self, in: s.window.contentView).first) }

    /// A search of this kind whose results are these rows, shown.
    private func found(_ s: Stage, _ shape: ValueShape, _ value: String, _ rows: [MemoryRow]) async {
        await s.rig.open()
        s.session.send(.shape(shape))
        await s.rig.search(rows.count, value: value)
        await draw(s)
        await answer(s, rows)
        await draw(s)
    }
    /// Answers the questions for rows that stand open.
    private func answer(_ s: Stage, _ rows: [MemoryRow]) async {
        for _ in 0..<8 {
            guard case .rows(let from, let count, _, _)? = s.rig.tool.open.first?.ask else { return }
            await s.rig.answer(.success(.rows(Array(rows.dropFirst(from).prefix(count)))))
        }
    }
    private func keep(_ s: Stage, _ places: IndexSet, as type: ValueType? = nil, _ rows: [MemoryRow]) async {
        let task = s.model.keep(places, as: type)
        await s.rig.settle()
        await answer(s, rows)
        await task?.value
    }
    private static func types(_ all: ValueType...) -> ScanDetail? { ScanTypes(bits: all.reduce(0) { $0 | ScanTypes.bit($1) }).map(ScanDetail.types) }
    private static let all = [
        MemoryRow(address: 0x1000, old: [7, 0, 0, 0], now: [7, 0, 0, 0], detail: types(.int8, .uint8, .int16, .uint16, .int32, .uint32)),
        MemoryRow(address: 0x1007, old: [7], now: [8], detail: types(.int8, .uint8)),
    ]
    /// 4:7 W:4 F:1.5
    private static let group = [0x1000, 0x2000].map { at in
        MemoryRow(address: at, old: [7, 0, 0, 0, 0, 0, 0xC0, 0x3F], now: [7, 0, 0, 0, 0, 0, 0, 0x40], detail: .parts([ScanPart(distance: 0, count: 4), ScanPart(distance: 8, count: 4)]))
    }
    private static let line = "4:7 W:4 F:1.5"

    // MARK: all number types

    func testAResultOfAllTypesSaysWhatFitsAndIsKeptAsTheLikeliest() async throws {
        let s = try await stage()
        await found(s, .allNumbers, "7", Self.all)
        let pane = try pane(s)
        XCTAssertEqual((0..<2).map { pane.text($0, .more).text }, ["4, 2, 1 bytes", "1 byte"])
        XCTAssertEqual((0..<2).map { pane.text($0, .now).text }, ["7", "8"])
        XCTAssertFalse(pane.table.tableColumns.contains(where: \.isHidden))
        XCTAssertEqual(pane.menu(at: 0)?.items.map(\.title).filter { $0.hasPrefix("Keep as") }.count, 6)
        pane.table.selectRowIndexes([0, 1], byExtendingSelection: false)
        XCTAssertEqual(pane.menu(at: 0)?.items.map(\.title).filter { $0.hasPrefix("Keep as") }.count, 2, "only what fits at both")
        await keep(s, [0, 1], Self.all)
        XCTAssertEqual(s.kept.shown.map { s.kept[$0.id]?.data?.kind }, [.number(.int32), .number(.int8)])
    }

    func testATypeThatDoesNotFitIsNotKept() async throws {
        let s = try await stage()
        await found(s, .allNumbers, "7", Self.all)
        await keep(s, [0, 1], as: .int16, Self.all)
        XCTAssertEqual(s.kept.shown.map { s.kept[$0.id]?.data?.kind }, [.number(.int16)])
        XCTAssertEqual(s.model.note, "Kept 1 of 2.")
        await keep(s, [1], as: .double, Self.all)
        XCTAssertEqual(s.kept.count, 1)
    }

    // MARK: bits

    func testABitResultSaysItsBitAndIsKeptWithIt() async throws {
        let s = try await stage()
        let rows = [MemoryRow(address: 0x1000, old: [0x68], now: [0xE9], detail: .bit(3)), MemoryRow(address: 0x1001, old: [0x68], now: [0x69], detail: .bit(3))]
        await found(s, .bits, "1101", rows)
        let pane = try pane(s)
        XCTAssertEqual(pane.text(0, .more).text, "bit 3")
        XCTAssertEqual([pane.text(0, .old).text, pane.text(1, .now).text], ["1101", "1101"])
        XCTAssertFalse(pane.text(1, .now).isChanged, "another bit of the byte changed")
        XCTAssertEqual(s.model.whyNotKeep, "Select results first.")
        XCTAssertEqual(s.model.whyNotChange, "Keep it first: its value can be changed in the list below.")
        await keep(s, [0, 1], rows)
        XCTAssertEqual(s.kept.shown.map { s.kept[$0.id]?.data?.kind }, Array(repeating: KeptBits(first: 3, count: 4).map { .bits($0) }, count: 2))
        XCTAssertEqual(s.kept.shown.map { s.kept.address(of: $0.id) }, [.at(0x1000), .at(0x1001)])
    }

    // MARK: texts and bytes (#3590)

    func testAFoundTextIsKeptInItsFormAndAsLongAsItWasTyped() async throws {
        let s = try await stage(), wide = Array("Closed".utf16).flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        let rows = [MemoryRow(address: 0x1000, old: Array("closed".utf8), now: Array("closed".utf8), form: .utf8), MemoryRow(address: 0x2000, old: wide, now: wide, form: .utf16)]
        await found(s, .text, "closed", rows)
        XCTAssertEqual(s.model.whyNotKeep, "Select results first.")
        XCTAssertEqual(s.model.whyNotChange, "Keep it first: its value can be changed in the list below.")
        await keep(s, [0, 1], rows)
        XCTAssertEqual(s.kept.shown.map { s.kept[$0.id]?.data?.kind }, [.text(.utf8, try XCTUnwrap(KeptLength(6)), isEnded: false), .text(.utf16, try XCTUnwrap(KeptLength(12)), isEnded: false)])
        XCTAssertEqual(s.kept.shown.map { s.kept.address(of: $0.id) }, [.at(0x1000), .at(0x2000)])
        XCTAssertEqual(s.model.note, "Kept 2.")
    }

    func testFoundBytesAreKeptWithTheirGaps() async throws {
        let s = try await stage(), rows = [MemoryRow(address: 0x1000, old: [0x0A, 0x77, 0x1B], now: [0x0A, 0x78, 0x1B])]
        await found(s, .bytes, "0A ?? 1B", rows)
        await keep(s, [0], rows)
        XCTAssertEqual(s.kept.shown.map { s.kept[$0.id]?.data?.kind }, [.bytes(try XCTUnwrap(KeptLength(3)))])
    }

    /// No search takes so long a text today: for the day when one does.
    func testATextLongerThanARowIsNotKept() async throws {
        let s = try await stage(), long = [UInt8](repeating: 0x61, count: KeptLength.limit + 1), rows = [MemoryRow(address: 0x1000, old: long, now: long, form: .utf8)]
        await found(s, .text, "closed", rows)
        await keep(s, [0], rows)
        XCTAssertEqual(s.kept.count, 0)
        XCTAssertEqual(s.model.note, "None was kept: a row of the list has 65,536 bytes at most, and this is longer.")
    }

    // MARK: several values

    func testAResultOfSeveralValuesOpensAndIsKeptAsAGroup() async throws {
        let s = try await stage()
        await found(s, .together, Self.line, Self.group)
        let pane = try pane(s)
        XCTAssertEqual(pane.table.numberOfRows, 2)
        XCTAssertEqual([pane.text(0, .old).text, pane.text(0, .more).text], ["7; 1.5", "2 values"])
        pane.open(0, true)
        XCTAssertEqual(pane.table.numberOfRows, 4)
        XCTAssertEqual((0..<4).map { pane.text($0, .now).text }, ["7; 2", "7", "2", "7; 2"])
        XCTAssertEqual(pane.text(2, .more).text, "Float")
        XCTAssertTrue(pane.text(2, .address).text.hasSuffix("0x1008"))
        XCTAssertTrue(pane.spoken(2).hasPrefix("Value 2, 0x1008, 2, changed"))
        pane.table.selectRowIndexes([3], byExtendingSelection: false)
        XCTAssertEqual(s.model.chosen, [1], "the row below an open one is the second result")
        pane.open(0, false)
        XCTAssertEqual(pane.table.numberOfRows, 2)
        XCTAssertEqual(s.model.chosen, [1])
        await keep(s, [1], Self.group)
        XCTAssertEqual(s.kept.count, 3)
        let rows = s.kept.shown.map { s.kept[$0.id]?.data }
        XCTAssertEqual(rows, [nil, KeptData(place: .address(0x2000), kind: .int32), KeptData(place: .address(0x2008), kind: .float)])
        XCTAssertEqual(s.model.note, "Kept 1.")
    }

    func testAGroupIsKeptWholeOrNotAtAll() async throws {
        let s = try await stage()
        await found(s, .together, Self.line, Self.group)
        s.model.kept.add((0..<9_996).map { KeptContent(data: KeptData(place: .address($0), kind: .uint8)) })
        await keep(s, [0, 1], Self.group)
        XCTAssertEqual(s.kept.count, 9_999, "room for four rows, a group takes three")
        XCTAssertEqual(s.model.note, "Kept 1 of 2. The kept list is full.")
    }

    func testWhatTheResultsAreGoesBackWithUndo() async throws {
        let s = try await stage()
        await found(s, .together, "4:7", [])
        XCTAssertEqual(s.session.sought?.count, 1)
        s.session.send(.undo)
        s.session.send(.search)
        await s.rig.search(1, value: "4:7")
        s.session.send(.value("4:7 4:8"))
        s.session.send(.next)
        while case .rows? = s.rig.tool.open.first?.ask { await s.rig.answer(.success(.rows([]))) }
        await s.rig.answer(.success(.started))
        await s.rig.say(.done(found: 1))
        XCTAssertEqual(s.session.sought?.count, 2)
        s.session.send(.undo)
        XCTAssertEqual(s.session.sought?.count, 1)
    }

    // MARK: how much

    func testHowMuchIsLookedThroughIsAskedOnlyWhenSomethingChanged() async throws {
        let s = try await stage()
        XCTAssertEqual(s.rig.tool.counted.count, 0)
        await s.rig.open()
        await draw(s)
        XCTAssertEqual(s.model.amount.bytes, 0x4000)
        let asked = s.rig.tool.counted.count
        for text in ["1", "12", "123"] { s.session.send(.value(text)) }
        await draw(s)
        XCTAssertEqual(s.rig.tool.counted.count, asked, "a value changes nothing of it")
        s.session.send(.start("2000"))
        s.session.send(.end("8800"))
        await draw(s)
        XCTAssertEqual(s.model.amount.bytes, 0x2000 + 0x800, "from both parts of the list")
        s.model.isVisible = false
        let hidden = s.rig.tool.counted.count
        s.session.send(.allPages)
        await draw(s)
        XCTAssertEqual(s.rig.tool.counted.count, hidden, "nothing is asked while nobody sees it")
        s.model.isVisible = true
        await draw(s)
        XCTAssertGreaterThan(s.rig.tool.counted.count, hidden)
        XCTAssertEqual(ProcessLabAmount.shared(MemoryRegion(start: .max - 1, size: 9), .all), 1)
        s.session.close()
        await draw(s)
        XCTAssertNil(s.session.panel.amount(s.model.amount.bytes))
    }

    /// #3570: both sizes, asked for once; with the range too.
    func testTheAmountOfOnlyChangedMemoryIsSaidBesideAllOfIt() async throws {
        let s = try await stage()
        await s.rig.open()
        await draw(s)
        func said() -> [UInt64?] { [s.model.amount.bytes, s.model.amount.all] }
        XCTAssertEqual(said(), [0x4000, nil])
        s.session.send(.changedOnly(true))
        await draw(s)
        XCTAssertEqual(said(), [0x1000, 0x4000])
        let asked = s.rig.tool.counted.count
        await draw(s)
        XCTAssertEqual(s.rig.tool.counted.count, asked, "nothing changed")
        s.session.send(.start("2800"))
        await draw(s)
        XCTAssertEqual(said(), [0x800, 0x1800 + 0x1000])
        s.session.send(.changedOnly(false))
        await draw(s)
        XCTAssertEqual(said(), [0x1800 + 0x1000, nil])
        s.lab.close()
    }

    /// #3570: the switch and what it leaves out, in two text sizes and both themes; drawn to a folder when there is one, for the eye.
    func testOnlyChangedMemoryFitsThePanel() async throws {
        _ = ThemeStore.shared
        let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"], saved = (ThemeRuntime.palette, NSApp?.appearance, ThemeRuntime.scale)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1; ThemeRuntime.scale = saved.2 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            NSApp?.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            for size in [1, 1.15] {
                ThemeRuntime.scale = size
                let small = ProcessLabView.smallestSize(scale: size), s = try await stage(NSSize(width: small.width, height: 900 * size))
                s.window.appearance = NSApp?.appearance
                await s.rig.open()
                for event in [ScanEvent.rule(.unknown), .changedOnly(true)] { s.session.send(event) }
                await draw(s)
                let item = ProcessLabItem(.changedOnly, s.session.panel), drawn = NSHostingView(rootView: ProcessLabControl(item: item, model: s.model)).fittingSize
                XCTAssertTrue(item.hint.hasSuffix(ScanWords.changedOnly))
                XCTAssertGreaterThan(drawn.height, 0)
                XCTAssertLessThan(drawn.width, (ProcessLabPanelView.width - ProcessLabPanelView.labels - 28) * size - 15, "beside the names, with a scroll bar that stays")
                if let dir { try await save("\(dir)/changed-\(size)-\(isDark ? "dark" : "light").png", s) }
                s.lab.close()
            }
        }
    }

    // MARK: sizes and pictures

    func testThePanelOfEachKindIsNotWiderThanItsPlace() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [0.85, 1, 1.15] {
            ThemeRuntime.scale = size
            for (shape, text) in [(ValueShape.allNumbers, "7"), (.bits, "1"), (.together, "4000000000 4:12x")] {
                let s = try await stage(ProcessLabView.smallestSize(scale: size))
                await s.rig.open()
                for event in [ScanEvent.shape(shape), .value(text), .row(.add), .asNumber(true)] { s.session.send(event) }
                await draw(s)
                let page = try XCTUnwrap(s.window.contentView), right = page.bounds.width + 0.5, left = page.bounds.width - ProcessLabPanelView.width * size - 0.5
                XCTAssertEqual(page.bounds.width, ProcessLabView.smallestSize(scale: size).width, accuracy: 0.5)
                let fields = Self.views(NSTextField.self, in: page).filter { $0.isEditable && !$0.isHiddenOrHasHiddenAncestor && $0.convert($0.bounds, to: page).midX > left }
                XCTAssertGreaterThan(fields.count, 3)
                for field in fields {
                    let frame = field.convert(field.bounds, to: page)
                    XCTAssertTrue(frame.minX >= left && frame.maxX <= right, "\(shape) at \(size): \(field.accessibilityLabel() ?? "")")
                    XCTAssertGreaterThan(frame.width, 60 * size, "\(shape) at \(size): \(field.accessibilityLabel() ?? "")")
                }
                s.lab.close()
            }
        }
    }

    /// #3458: in the narrowest window, in two text sizes and both themes; drawn to a folder when there is one, for the eye.
    func testCompareAndRepeatFitThePanel() async throws {
        _ = ThemeStore.shared
        let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"], saved = (ThemeRuntime.palette, NSApp?.appearance, ThemeRuntime.scale)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1; ThemeRuntime.scale = saved.2 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            NSApp?.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            for size in [1, 1.15] {
                ThemeRuntime.scale = size
                let s = try await stage(ProcessLabView.smallestSize(scale: size))
                s.window.appearance = NSApp?.appearance
                await s.rig.open()
                await s.rig.search(3)
                for _ in 0..<2 {
                    s.session.show(nil)
                    s.session.send(.rule(.changed))
                    s.session.send(.next)
                    while case .rows? = s.rig.tool.open.first?.ask { await s.rig.answer(Rig.rows(0..<3)) }
                    await s.rig.answer(.success(.started))
                    await s.rig.say(.done(found: 3))
                }
                for event in [ScanEvent.base(.number(2)), .repeats(true)] { s.session.send(event) }
                await draw(s)
                XCTAssertEqual(s.session.panel.base, .number(2))
                for control in [ScanControl.base, .repeats] {
                    let drawn = NSHostingView(rootView: ProcessLabControl(item: ProcessLabItem(control, s.session.panel), model: s.model)).fittingSize
                    XCTAssertGreaterThan(drawn.height, 0, "\(control) at \(size)")
                    XCTAssertLessThan(drawn.width, ProcessLabPanelView.width * size, "\(control) at \(size)")
                }
                XCTAssertEqual(try XCTUnwrap(s.window.contentView).bounds.width, ProcessLabView.smallestSize(scale: size).width, accuracy: 0.5)
                if let dir { try await save("\(dir)/compare-\(size)-\(isDark ? "dark" : "light").png", s) }
                s.lab.close()
            }
        }
    }

    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua)
            NSApp?.appearance = look
            for (shape, value, rows) in [(ValueShape.allNumbers, "7", Self.all), (.bits, "1?", [MemoryRow(address: 0x1000, old: [0x68], now: [0x68], detail: .bit(3))]), (.together, Self.line, Self.group)] {
                let s = try await stage(ProcessLabView.smallestSize(scale: ThemeRuntime.scale))
                s.window.appearance = look
                await s.rig.open()
                for event in [ScanEvent.shape(shape), .value(value)] { s.session.send(event) }
                try await save("\(dir)/kinds-\(shape)-before-\(isDark ? "dark" : "light").png", s)
                await found(s, shape, value, rows)
                if shape == .together { try pane(s).open(0, true) }
                try await save("\(dir)/kinds-\(shape)-found-\(isDark ? "dark" : "light").png", s)
                s.lab.close()
            }
        }
    }
    private func save(_ path: String, _ s: Stage) async throws {
        await draw(s)
        let page = try XCTUnwrap(s.window.contentView)
        // One that draws more than its place would paint over the others.
        for view in Self.views(NSView.self, in: page) { view.clipsToBounds = true }
        let rep = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
        page.cacheDisplay(in: page.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }
}
