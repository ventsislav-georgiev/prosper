import AppKit
import SwiftUI
import XCTest
@testable import ImageUsesCore
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3623: the fixed addresses that the code of a library uses, over made-up libraries, in windows that are never on screen.
@MainActor
final class ProcessLabFixedTests: XCTestCase {
    private typealias A = ArmWord
    private typealias M = ImageUsesMaker

    /// Two libraries, 16 MB apart. All of it is made up.
    private final class Program: ProgramModuleSource, ImageSource, @unchecked Sendable {
        let paths = ["/opt/lib/libone.dylib", "/opt/lib/libtwo.dylib"]
        private let memory: FakeTarget
        private let lock = NSLock()
        private var blocks: [@Sendable () -> Void] = []

        init(_ makers: [ImageUsesMaker]) {
            memory = FakeTarget(makers.enumerated().flatMap { place, maker -> [(UInt64, [UInt8])] in
                let file = maker.build(), start = Program.start(place)
                return [(start, Array(file.prefix(Int(M.tablesAt))) + [UInt8](repeating: 0, count: 0x8000)), (start + 0x10_0000, Array(file.dropFirst(Int(M.tablesAt))))]
            })
        }
        static func start(_ place: Int) -> UInt64 { M.base + UInt64(place + 1) << 24 }
        func stamp() throws(ReadFault) -> UInt64 { 1 }
        func modules() throws(ReadFault) -> [ProgramModuleFound]? { paths.enumerated().map { ProgramModuleFound(path: $1, header: Program.start($0), isMain: $0 == 0) } }
        func sharedCache() -> ProgramSharedCache? { nil }
        func read(_ offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int { try memory.read(offset, into: buffer) }
        func add(_ block: @escaping @Sendable () -> Void) { lock.withLock { blocks.append(block) } }
        func all() { for _ in 0..<200 { guard let block = lock.withLock({ blocks.isEmpty ? nil : blocks.removeFirst() }) else { return }; block() } }
    }
    private final class Hands {
        var isHeld = false, blocks: [@Sendable () -> Void] = [], bytes: [UInt64] = [], kept: [(places: [KeptPlace], type: ValueType, all: Int)] = []
        func step() { if !blocks.isEmpty { blocks.removeFirst()() } }
    }
    private final class Box: @unchecked Sendable { @MainActor weak var files: ProcessLabFiles? }

    private static func maker(_ id: UInt8, _ targets: [UInt64]) -> ImageUsesMaker {
        let code = targets.enumerated().map { A.adr(0, 0x1000 + UInt64($0) * 4, $1) } + [A.ret]
        var maker = M(sections: [.init(name: "__text", at: 0x1000, bytes: M.words(code), flags: M.code),
                                 .init(name: "__cstring", at: 0x2000, bytes: Array("Hello there".utf8) + [0], flags: M.texts),
                                 .init(name: "__data", at: 0x4100, bytes: [UInt8](repeating: 0, count: 0x3000))], starts: [0x1000])
        maker.uuid = [UInt8](repeating: id, count: 16)
        return maker
    }
    private static let first: [UInt64] = [0x4110, 0x4100, 0x4200, 0x4200, 0x2000, 0x4200, 0x4110], second: [UInt64] = [0x4300]

    private struct Stage {
        let rig: LabSessionRig, program: Program, names: ProgramNames, files: ProcessLabFiles, uses: ProcessLabUses, held: ProcessLabFilesWindow, window: NSWindow, hands: Hands
        @MainActor var fixed: ProcessLabFixedList { files.fixed }
        /// The questions for values that wait for an answer.
        @MainActor var open: [[MemorySpot]] { rig.tool.open.compactMap { if case .values(let spots) = $0.ask { spots } else { nil } } }
        @MainActor var asked: [[MemorySpot]] { rig.tool.asked.compactMap { if case .values(let spots) = $0 { spots } else { nil } } }
    }

    private func stage(_ one: [UInt64] = ProcessLabFixedTests.first, size: NSSize? = nil, looksThrough: Bool = true) async throws -> Stage {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), hands = Hands(), box = Box(), program = Program([Self.maker(1, one), Self.maker(2, Self.second)])
        let names = ProgramNames(modules: program, memory: program, run: { program.add($0) }, onChange: { DispatchQueue.main.async { MainActor.assumeIsolated { box.files?.comeSoon() } } })
        await rig.open()
        let files = ProcessLabFiles(session: rig.session, clock: ProcessLabClock(every: { LabSessionRig.Beat($0, true, $1) }, once: { LabSessionRig.Beat($0, false, $1) }),
                                    now: { 100 }, run: { $0() }, names: { _ in names })
        box.files = files
        let uses = ProcessLabUses(session: rig.session, run: { hands.isHeld ? hands.blocks.append($0) : $0() }, open: { _ in nil }, names: { _ in names })
        uses.onShowBytes = { hands.bytes.append($0) }
        files.texts.uses = uses
        files.fixed.onKeep = { hands.kept.append(($0, $1, $2)); return "Kept." }
        let held = ProcessLabFilesWindow(files)
        (held.present, held.rememberFrame, held.isCovered) = ({ _ in }, { _ in }, { _ in false })
        held.show()
        let window = try XCTUnwrap(held.window)
        window.setContentSize(size ?? ProcessLabFilesView.usualSize(scale: ThemeRuntime.scale))
        addTeardownBlock { @MainActor in held.close(); uses.close() }
        let s = Stage(rig: rig, program: program, names: names, files: files, uses: uses, held: held, window: window, hands: hands)
        for _ in 0..<3 { program.all(); await draw(s) }
        files.page = .fixed
        await draw(s)
        if looksThrough {
            files.texts.begin()
            await draw(s)
        }
        return s
    }
    private func draw(_ s: Stage) async {
        for _ in 0..<4 {
            s.window.contentView?.layoutSubtreeIfNeeded()
            await s.rig.settle()
        }
    }
    private func choose(_ s: Stage, _ place: Int) async throws {
        s.files.list.selection = [ProcessLabFiles.key(try module(s, place).id)]
        await draw(s)
    }
    private func module(_ s: Stage, _ place: Int) throws -> ProgramModule { try XCTUnwrap(s.names.modules?.all.first { $0.path == s.program.paths[place] }) }
    /// Each open question is answered with this number everywhere; nil: nothing can be read.
    private func give(_ s: Stage, _ number: Int64?) async {
        for _ in 0..<s.open.count {
            guard let spots = s.open.first else { break }
            await s.rig.answer(.success(.values(spots.map { spot in number.map { Array(M.bytes($0).prefix(spot.count)) } })))
        }
    }
    private func column(_ s: Stage, _ id: String) -> [String] { (0..<s.fixed.rowCount).map { s.fixed.rowText($0, id).text } }
    private func item(_ items: [NSMenuItem], _ title: String) throws -> ProcessMenuItem { try XCTUnwrap(items.first { $0.title == title } as? ProcessMenuItem, title) }
    private static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    // MARK: the rows

    func testTheAddressesWithTheirUsesAndValues() async throws {
        let s = try await stage(), start = Program.start(0)
        XCTAssertEqual(column(s, "address"), ["libone.dylib+0x4100", "libone.dylib+0x4110", "libone.dylib+0x4200"])
        XCTAssertEqual(column(s, "uses"), ["1", "2", "3"])
        XCTAssertEqual(s.fixed.rowText(0, "address").hint, ProcessLabFiles.hex(start + 0x4100))
        XCTAssertEqual(s.fixed.countWords, "3 addresses")
        XCTAssertNil(s.fixed.under, "nothing is missing")
        XCTAssertEqual(column(s, "value"), ["\u{2026}", "\u{2026}", "\u{2026}"])
        XCTAssertEqual(s.fixed.rowSpoken(0), "libone.dylib+0x4100, 1 use, value not read")
        XCTAssertEqual(s.open, [[0x4100, 0x4110, 0x4200].map { MemorySpot(address: start + $0, count: 4) }])
        await give(s, -7)
        XCTAssertEqual(column(s, "value"), ["-7", "-7", "-7"])
        XCTAssertEqual(s.fixed.rowSpoken(2), "libone.dylib+0x4200, 3 uses, value -7")
        s.fixed.type = .int64
        XCTAssertEqual(column(s, "value"), ["\u{2026}", "\u{2026}", "\u{2026}"], "nothing of the other type")
        await s.rig.settle()
        XCTAssertEqual(s.open.last?.map(\.count), [8, 8, 8])
        await give(s, nil)
        XCTAssertEqual(column(s, "value"), ["Cannot be read", "Cannot be read", "Cannot be read"])
        XCTAssertEqual(s.fixed.rowSpoken(1), "libone.dylib+0x4110, 2 uses, value cannot be read")
    }

    func testTheFilterTheSmallestCountAndBothOrders() async throws {
        let s = try await stage()
        func typed(_ text: String) async -> [String] { s.fixed.typed = text; await draw(s); return column(s, "address").map { String($0.suffix(6)) } }
        var found = await typed("+0X41")
        XCTAssertEqual(found, ["0x4100", "0x4110"])
        found = await typed("0x4101 - 0x4200")
        XCTAssertEqual(found, ["0x4110", "0x4200"], "both ends count")
        found = await typed("0x1-0xffffffffffffffff")
        XCTAssertEqual(found.count, 3, "over the last address there is")
        found = await typed("nothing like it")
        XCTAssertEqual(found, [])
        XCTAssertEqual(s.fixed.instead, "No address fits this filter.")
        _ = await typed("")
        s.fixed.clickRowColumn("uses")
        await draw(s)
        XCTAssertEqual(column(s, "uses"), ["3", "2", "1"])
        s.fixed.clickRowColumn("uses")
        await draw(s)
        XCTAssertEqual(column(s, "uses"), ["1", "2", "3"])
        s.fixed.clickRowColumn("address")
        s.fixed.clickRowColumn("address")
        await draw(s)
        XCTAssertEqual(column(s, "uses"), ["3", "2", "1"], "from the last address on")
        s.fixed.least = 2
        await draw(s)
        XCTAssertEqual(column(s, "uses"), ["3", "2"])
        XCTAssertNil(ProcessLabFixedRows.range("0x5-0x4"))
        XCTAssertNil(ProcessLabFixedRows.range("0x10000000000000000-0x2"))
        XCTAssertNil(ProcessLabFixedRows.range("de-ad"), "a name can be so")
        XCTAssertNil(ProcessLabFixedRows.addresses(.max ... .max, from: 1))
    }

    func testTooManyForAnotherOrderIsSaid() async throws {
        let s = try await stage(), library = try XCTUnwrap(s.uses.library(try module(s, 0)))
        func rows(_ typed: String, _ column: ProcessLabFixedRows.Column, _ isWanted: Bool = true) -> ProcessLabFixedRows? {
            ProcessLabFixedRows(1, library, 0, name: "one", own: nil, typed: typed, least: 1, sort: .init(column: column), most: 2, isWanted: { isWanted })
        }
        let many = try XCTUnwrap(rows("", .uses)), cut = try XCTUnwrap(rows("one", .address))
        XCTAssertEqual([many.isTooMany, many.isCut], [true, false])
        XCTAssertEqual(many.rows(around: 2)?.all.map(\.count), [1, 2, 3], "all of them, by address")
        XCTAssertEqual([cut.isTooMany, cut.isCut], [false, true])
        XCTAssertEqual(cut.count, 2)
        XCTAssertNil(rows("", .address, false))
    }

    func testOnlyTheRowsInSightAreReadAndOnlyWhileTheyAre() async throws {
        let s = try await stage((0..<600).map { 0x4100 + UInt64($0) * 8 }), pane = try XCTUnwrap(s.fixed.pane), start = Program.start(0)
        XCTAssertEqual(s.fixed.rowCount, 600)
        func sight() -> Range<Int> { let part = pane.table.rows(in: pane.table.visibleRect); return part.location..<part.location + part.length }
        XCTAssertGreaterThan(sight().count, 0)
        XCTAssertLessThan(sight().count, 100)
        XCTAssertEqual(s.open.map { $0.map(\.address) }, [sight().map { start + 0x4100 + UInt64($0) * 8 }])
        pane.table.scrollRowToVisible(599)
        await draw(s)
        XCTAssertEqual(s.open.count, 1, "one question at a time")
        await give(s, 5)
        XCTAssertEqual(s.asked.last?.last?.address, start + 0x4100 + 599 * 8, "then those in sight now")
        XCTAssertEqual(s.asked.last?.count, sight().count)
        XCTAssertEqual(s.fixed.rowText(599, "address").text, "libone.dylib+0x53B8", "over the pages")
        await give(s, 6)
        XCTAssertEqual(s.fixed.rowText(599, "value").text, "6")
        let before = s.asked.count
        s.files.isVisible = false
        await draw(s)
        XCTAssertEqual(s.asked.count, before, "covered")
        s.files.isVisible = true
        await draw(s)
        XCTAssertEqual(s.asked.count, before + 1)
        await give(s, 6)
        s.files.page = .texts
        await draw(s)
        XCTAssertEqual(s.asked.count, before + 1, "another page")
    }

    /// The beat reads anew, and ends with the page.
    func testTheBeatEndsWhenNothingIsSeen() async throws {
        let rig = LabSessionRig(), s = try await stage()
        await give(s, 1)
        final class Beats { var all: [() -> LabSessionRig.Beat?] = [] }
        let beats = Beats(), list = ProcessLabFixedList(s.files.texts, clock: ProcessLabClock(every: { seconds, body in
            let beat = LabSessionRig.Beat(seconds, true, body)
            beats.all.append { [weak beat] in beat }
            return beat
        }, once: { LabSessionRig.Beat($0, false, $1) }))
        func live() -> [LabSessionRig.Beat] { beats.all.compactMap { $0() } }
        list.see(true)
        await rig.settle()
        XCTAssertEqual(live().count, 0, "no row is in sight")
        list.rowsSeen(0..<3)
        await rig.settle()
        XCTAssertEqual(live().map(\.seconds), [ProcessLabSession.beat])
        await give(s, 2)
        live().forEach { $0.body() }
        await rig.settle()
        await give(s, 3)
        XCTAssertEqual(list.rowText(0, "value").text, "3")
        list.see(false)
        XCTAssertEqual(live().count, 0)
    }

    // MARK: late answers

    func testALateAnswerOfTheLibraryBeforeCountsForNothing() async throws {
        let s = try await stage(), two = try module(s, 1)
        XCTAssertEqual(s.open.count, 1, "the values of the first one are asked for")
        // The rows are made, and on the way, when another file is chosen.
        s.hands.isHeld = true
        s.fixed.typed = "0x42"
        s.hands.step()
        s.files.texts.follow(two, s.names)
        XCTAssertTrue(s.fixed.found == nil)
        await s.rig.settle()
        XCTAssertTrue(s.fixed.found == nil, "rows of another file")
        XCTAssertEqual(s.fixed.typed, "")
        s.hands.isHeld = false
        s.files.texts.begin()
        await draw(s)
        XCTAssertEqual(column(s, "address"), ["libtwo.dylib+0x4300"])
        XCTAssertEqual(s.open.count, 2)
        await s.rig.answer(.success(.values((s.open.first ?? []).map { _ in M.bytes(Int32(77)) })))
        XCTAssertEqual(column(s, "value"), ["\u{2026}"], "a value of another file")
        await give(s, 8)
        XCTAssertEqual(column(s, "value"), ["8"])
    }

    // MARK: the states

    func testEachStateSaysWhatItIs() async throws {
        let s = try await stage(looksThrough: false), texts = s.files.texts
        XCTAssertTrue(s.fixed.found == nil)
        XCTAssertEqual(texts.state, .never)
        XCTAssertEqual(s.asked, [], "nothing is read before somebody asks")
        s.hands.isHeld = true
        texts.begin()
        await draw(s)
        XCTAssertEqual(texts.statusWords, "Looking through the code: 0%")
        texts.stop()
        await draw(s)
        XCTAssertEqual(texts.state, .stopped)
        s.hands.blocks = []
        s.hands.isHeld = false
        texts.begin()
        await draw(s)
        await give(s, 4)
        XCTAssertEqual(s.fixed.rowCount, 3)
        await s.rig.say(.over(MemoryOver(.ended, "The program has ended.")))
        await draw(s)
        XCTAssertEqual(column(s, "value"), ["4", "4", "4"], "as they were")
        XCTAssertTrue(try XCTUnwrap(s.fixed.under).contains("The values are those read last."))
        XCTAssertFalse(s.fixed.openRow(0))
        XCTAssertEqual(s.fixed.rowMenu([0], present: { _ in }).filter { $0.isEnabled && !$0.isSeparatorItem }.map(\.title), ["Copy", "Copy Address"])
        let none = try await stage([0x2000])
        XCTAssertEqual(none.fixed.instead, "The code of this file uses no fixed address in its data.")
    }

    // MARK: what one can do

    func testWhatARowCanDo() async throws {
        let s = try await stage(), pane = try XCTUnwrap(s.fixed.pane), start = Program.start(0)
        var sheets: [ProcessLabUsesWindow] = []
        pane.present = { sheet, _ in if let sheet = sheet as? ProcessLabUsesWindow { sheets.append(sheet) } }
        let items = pane.menu(row: 2).items
        XCTAssertEqual(items.filter { !$0.isSeparatorItem }.map(\.title), ["Used By\u{2026}", "Show Bytes", "Add to List", "Copy", "Copy Address"])
        try item(items, "Used By\u{2026}").press()
        XCTAssertEqual(pane.table.onOpen?(2), true, "Return and a double click")
        XCTAssertEqual(sheets.map(\.list.address), [start + 0x4200, start + 0x4200])
        XCTAssertEqual(sheets.first?.list.rowCount, 3, "as many as the row says")
        sheets.forEach { $0.close() }
        try item(items, "Show Bytes").press()
        XCTAssertEqual(s.hands.bytes, [start + 0x4200])
        try item(items, "Add to List").press()
        XCTAssertEqual(s.hands.kept.last?.all, 1)
        XCTAssertEqual(s.fixed.note, "Kept.")
        // The pasteboard of the tests, never the real one.
        pane.table.onCopy?()
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "libone.dylib+0x4200\t\t3")
        try item(items, "Copy Address").press()
        XCTAssertEqual(Pasteboard.general.string(forType: .string), ProcessLabFiles.hex(start + 0x4200))
    }

    func testAKeptRowHoldsAfterANewStart() async throws {
        let s = try await stage()
        try await choose(s, 1)
        s.files.texts.begin()
        await draw(s)
        s.fixed.type = .double
        try item(s.fixed.rowMenu([0], present: { _ in }), "Add to List").press()
        let kept = try XCTUnwrap(s.hands.kept.last), place = try XCTUnwrap(kept.places.first)
        XCTAssertEqual(place.base, .library(.named("libtwo.dylib")))
        XCTAssertEqual(place.offset, PlaceDistance(exactly: 0x4300 as Int128))
        XCTAssertEqual(kept.type, .double)
        let list = KeptTableModel(locale: Locale(identifier: "en_US"))
        let model = ProcessLabModel(session: s.rig.session, picker: LabRig([]).picker, kept: list, icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil })
        XCTAssertEqual(model.keepFixed(kept.places, as: kept.type, of: 1), "Added 1 address to the list.")
        let row = try XCTUnwrap(list.list.children(of: nil).first.flatMap { list.list[$0]?.data })
        XCTAssertEqual(row.place, place)
        XCTAssertEqual(row.kind, .number(.double))
        XCTAssertEqual(model.keepFixed([.address(5)], as: .int32, of: 2),
                       "Added 1 of 2 addresses to the list. 1 without the file, which cannot be told from others: good only until the program ends.")
    }

    func testTheOwnNameIsShownAndFound() async throws {
        let s = try await stage(), names = s.names, address = Program.start(0) + 0x4110
        let own = ProcessLabOwnNames(session: s.rig.session, run: { $0() }, names: { _ in names })
        addTeardownBlock { @MainActor in own.close() }
        own.set(.names, isVisible: true)        // else it asks the program for nothing
        s.fixed.own = own
        XCTAssertEqual(column(s, "name"), ["\u{2013}", "\u{2013}", "\u{2013}"])
        final class End { var isIt = false }
        let end = End()
        let task = Task { @MainActor in _ = await own.add("coins", at: address); end.isIt = true }
        for _ in 0..<200 where !end.isIt || own.shown(at: address) == nil {
            s.program.all()
            own.come()
            await give(s, 1)
            await s.rig.settle()
        }
        task.cancel()
        XCTAssertEqual(column(s, "name"), ["\u{2013}", "coins", "\u{2013}"])
        XCTAssertTrue(s.fixed.rowSpoken(1).hasPrefix("libone.dylib+0x4110, coins, 2 uses, "))
        s.fixed.typed = "COIN"
        await draw(s)
        XCTAssertEqual(column(s, "name"), ["coins"])
    }

    // MARK: the look

    func testEverythingHasRoomAtTheSmallestSize() async throws {
        let s = try await stage(size: ProcessLabFilesView.smallestSize(scale: ThemeRuntime.scale)), root = try XCTUnwrap(s.window.contentView)
        s.fixed.least = 100
        s.fixed.type = .uint64
        await draw(s)
        let pane = try XCTUnwrap(s.fixed.pane)
        // Before the second head below is made, whose field would be the one that is known.
        s.window.makeFirstResponder(pane.table)
        s.files.find(from: s.window.firstResponder)
        XCTAssertEqual(((s.window.firstResponder as? NSTextView)?.delegate as? NSTextField)?.accessibilityLabel(), ProcessLabFilesView.fixedVoice)
        let head = ProcessLabFixedHead(fixed: s.fixed, texts: s.files.texts) { name, _ in Text(verbatim: name).lineLimit(1) }.environment(\._accessibilityReduceMotion, true)
        XCTAssertLessThanOrEqual(NSHostingController(rootView: head).sizeThatFits(in: NSSize(width: 10, height: 10)).width, root.bounds.width)
        let fields = Self.views(NSTextField.self, in: root).filter(\.isEditable).compactMap { $0.accessibilityLabel() }
        XCTAssertEqual(fields, [ProcessLabFilesView.filesVoice, ProcessLabFilesView.fixedVoice])
        XCTAssertEqual(pane.table.accessibilityLabel(), "Fixed addresses")
        XCTAssertLessThanOrEqual(s.fixed.rowColumns.reduce(0) { $0 + sz($1.least) }, root.bounds.width - 20, "also beside a bar that is always there")
        for (own, column) in zip(pane.table.tableColumns, s.fixed.rowColumns) {
            let text = NSAttributedString(string: column.title + " \u{25BC}", attributes: [.font: own.headerCell.font ?? NSFont.systemFont(ofSize: 11)])
            XCTAssertLessThan(text.size().width.rounded(.up) + 1, own.minWidth, column.title)
        }
    }

    /// For a person, only with a folder.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua)
            NSApp?.appearance = look
            for width in [980.0, 760] {
                let s = try await stage(size: NSSize(width: width, height: 440))
                s.window.appearance = look
                await give(s, 1_234)
                await draw(s)
                let page = try XCTUnwrap(s.window.contentView), picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
                page.cacheDisplay(in: page.bounds, to: picture)
                try XCTUnwrap(picture.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent("3623-\(Int(width))-\(isDark ? "dark" : "light").png"))
                s.held.close()
            }
        }
    }
}
