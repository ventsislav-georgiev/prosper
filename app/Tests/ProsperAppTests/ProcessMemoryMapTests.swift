import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

private let K: UInt64 = 1_024, M: UInt64 = 1 << 20

private func region(_ address: UInt64, _ size: UInt64 = 16 * K, tag: UInt32 = 0, rights: UInt32 = 3, most: UInt32 = 7, share: MemoryRegion.Share = .own,
                    pages: UInt32 = 0, copied: UInt32 = 0, dirtied: UInt32 = 0, alone: Bool = false, file: String? = nil) -> MemoryRegion {
    var one = MemoryRegion(address: address, size: size, protection: rights, mostProtection: most, file: file.map { MemoryRegion.File(path: $0, object: 9) })
    (one.tag, one.share, one.resident, one.copied, one.dirtied, one.isAlone) = (tag, share, pages, copied, dirtied, alone)
    return one
}

private func texts(_ one: MemoryRegion, page: UInt64 = 16_384) -> [ProcessMemoryColumn: String] {
    let line = ProcessMemoryLine(region: one, page: page)
    return Dictionary(uniqueKeysWithValues: ProcessMemoryColumn.allCases.map { ($0, line.cell($0).text) })
}

final class MemoryMapRegionTests: XCTestCase {
    func testKindsAndUses() {
        let rows: [(MemoryRegion, String, MemoryRegion.Use, String)] = [
            (region(0x1000, tag: 2), "MALLOC_SMALL", .heap, "Heap"),
            (region(0x1000, tag: 13), "MALLOC_PROB_GUARD", .heap, "Heap"),
            (region(0x1000, tag: 30), "Stack", .stack, "Stack"),
            (region(0x1000, tag: 30, rights: 0), "Stack", .guardPage, "Guard page"),
            (region(0x1000, tag: 1, rights: 0), "MALLOC", .guardPage, "Guard page"),
            (region(0x1000, tag: 1, rights: 0, most: 0), "MALLOC", .reserved, "Reserved"),
            (region(0x1000, tag: 31, rights: 0, most: 0), "Guard", .guardPage, "Guard page"),
            (region(0x1000, rights: 0, share: .empty), "VM_ALLOCATE", .reserved, "Reserved"),
            (region(0x1000, rights: 0, pages: 1), "VM_ALLOCATE", .other, ""),
            (region(0x1000, share: .empty), "VM_ALLOCATE", .other, ""),
            (region(0x1000, share: .trulyShared), "Shared memory", .other, ""),
            (region(0x1000, tag: 21, share: .shared), "IOKit", .other, ""),
            (region(0x1000, tag: 123), "Tag 123", .other, ""),
            (region(0x1000, tag: 4_000_000_000), "Tag 4000000000", .other, ""),
            (region(0x1000, tag: 255), "Application-specific 16", .other, ""),
            (region(0x1000, file: "/opt/example/a"), "Mapped file", .file, "/opt/example/a"),
            (region(0x1000, rights: 0, file: "/opt/example/a"), "Mapped file", .file, "/opt/example/a"),
            (region(0x1000, file: ""), "Mapped file", .file, ProcessCellContent.dash),
            (region(0x1_8000_0000, tag: 32, rights: 1, share: .empty), "Shared cache", .sharedCache, "Apple's libraries"),
            (region(0x1_F821_4000, rights: 1, share: .copyOnWrite, pages: 9), "Shared cache", .sharedCache, "Apple's libraries"),
            (region(0x1_7FFF_C000), "VM_ALLOCATE", .other, ""),
            (region(0xF_C000_0000), "VM_ALLOCATE", .other, ""),
            (region(0x2_0000_0000, tag: 2), "MALLOC_SMALL", .heap, "Heap"),
        ]
        for (one, kind, use, text) in rows {
            let name = "\(one.tag) \(ProcessMemoryLine.hex(one.address)) \(kind)"
            XCTAssertEqual(one.kind, kind, name)
            XCTAssertEqual(one.use, use, name)
            XCTAssertEqual(texts(one)[.use], text, name)
        }
        for tag in UInt32(0)...300 { XCTAssertFalse(MemoryRegion.name(ofTag: tag).isEmpty) }
    }

    func testPagesPrivateAndShared() {
        let rows: [(MemoryRegion, UInt32?, UInt32?)] = [
            (region(0, share: .own, pages: 5), 5, 0), (region(0, share: .ownAliased, pages: 5), 5, 0), (region(0, share: .empty), 0, 0),
            (region(0, share: .shared, pages: 5), 0, 5), (region(0, share: .trulyShared, pages: 5), 0, 5), (region(0, share: .sharedAliased, pages: 5), 0, 5),
            (region(0, share: .copyOnWrite, pages: 5, copied: 2), 2, 3), (region(0, share: .copyOnWrite, pages: 5, copied: 9), 5, 0),
            (region(0, share: .copyOnWrite, pages: 5, alone: true), 5, 0),
            (region(0, share: .none, pages: 5), nil, nil), (region(0, share: .other(99), pages: 5), nil, nil),
        ]
        for (one, own, shared) in rows {
            XCTAssertEqual(one.privatePages, own, "\(one.share)")
            XCTAssertEqual(one.sharedPages, shared, "\(one.share)")
        }
        var info = proc_regionwithpathinfo()
        (info.prp_prinfo.pri_pages_shared_now_private, info.prp_prinfo.pri_ref_count, info.prp_prinfo.pri_share_mode) = (3, 1, UInt32(SM_COW))
        let one = MemoryRegion(info)
        XCTAssertEqual([one.copied, one.isAlone ? 1 : 0], [3, 1])
        info.prp_prinfo.pri_ref_count = 2
        XCTAssertFalse(MemoryRegion(info).isAlone)

        let cow = region(0x1000, 8 * M, share: .copyOnWrite, pages: 3, copied: 1, dirtied: 2)
        for (page, wanted) in [(UInt64(4_096), ["12 KB", "4 KB", "8 KB", "8 KB", ""]), (16_384, ["48 KB", "16 KB", "32 KB", "32 KB", ""])] {
            let all = texts(cow, page: page)
            XCTAssertEqual([all[.resident], all[.own], all[.shared], all[.dirty], all[.swapped]], wanted, "0 is empty")
        }
        XCTAssertEqual(texts(region(0x1000, 0))[.size], "0 KB", "but not here")
        XCTAssertEqual(texts(region(0x1000, share: .other(9), pages: 1))[.own], ProcessCellContent.dash)
        XCTAssertEqual(ProcessMemoryLine(region: region(0, pages: .max), page: .max).bytes(.max), .max, "too many for a number")
        XCTAssertGreaterThan(MemoryMapReading.kernelPage, 4_095)
    }

    func testRightsInWords() {
        XCTAssertEqual((UInt32(0)...7).map(ProcessMemoryLine.short), ["---", "r--", "-w-", "rw-", "--x", "r-x", "-wx", "rwx"])
        XCTAssertEqual([0, 1, 3, 5, 7].map(ProcessMemoryLine.words), ["no access", "readable", "readable and writable", "readable and executable", "readable, writable and executable"])
        let line = ProcessMemoryLine(region: region(0x16F0_0000, 8 * M, tag: 30), page: 16_384)
        XCTAssertEqual(line.spoken, "Stack, 8 MB, readable and writable, at 0x16f00000")
        XCTAssertEqual(line.cell(.protection).hint, "readable and writable")
        XCTAssertEqual(ProcessMemoryLine(region: region(0x1000, rights: 5, file: "/opt/example/liba.dylib"), page: 1).spoken, "Mapped file, liba.dylib, 16 KB, readable and executable, at 0x1000")
    }

    func testFreeRangesAreTheGapsBetweenTwo() {
        func rows(_ all: [MemoryRegion], _ on: Set<ProcessMemoryOption> = []) -> [String] {
            ProcessMemoryRows(MemoryMapReading(all), page: 16_384, on).rows.map { "\($0.cells[1].text) \($0.id)" }
        }
        let a = region(0x10_0000, 0x1000, tag: 1), b = region(0x10_1000, 0x1000, tag: 1), c = region(0x20_0000, 0x1000, tag: 1)
        XCTAssertEqual(rows([a, b, c]), ["MALLOC 0x100000", "MALLOC 0x101000", "Free 0x102000", "MALLOC 0x200000"], "none before the first, none where two meet")
        XCTAssertEqual(rows([a, b, c], [.hideFree]).count, 3)
        XCTAssertEqual(rows([]), [])
        XCTAssertEqual(rows([region(.max - 10, 100, tag: 1), c]).count, 2, "past the last address, and out of order")
    }

    func testOptionsAndColours() {
        func option(_ one: MemoryRegion) -> String? { ProcessMemoryLine(region: one, page: 1).row([]).option }
        XCTAssertEqual(option(region(0, tag: 30, rights: 0)), "hideGuard", "also without rights and pages: a guard page first")
        XCTAssertEqual(option(region(0, rights: 0)), "hideReserved")
        XCTAssertTrue(option(region(0)) == nil)
        XCTAssertEqual(ProcessMemoryOption.all.map(\.title), ["Hide Free Ranges", "Hide Reserved Ranges", "Hide Guard Pages", "Highlight Private", "Highlight Executable", "Highlight Changed"])
        XCTAssertEqual(ProcessMemoryOption.all.map(\.isUsual), [true, true, false, false, false, false])

        let every = region(0, rights: 5, share: .copyOnWrite, pages: 3, copied: 1)
        func colour(_ one: MemoryRegion, _ on: Set<ProcessMemoryOption>) -> ProcessRowKind? { ProcessMemoryLine(region: one, page: 1).colour(on) }
        XCTAssertEqual(colour(every, [.highlightExecutable, .highlightChanged, .highlightPrivate]), .executable)
        XCTAssertEqual(colour(every, [.highlightChanged, .highlightPrivate]), .changed)
        XCTAssertEqual(colour(every, [.highlightPrivate]), .privatePages)
        XCTAssertTrue(colour(every, []) == nil)
        XCTAssertTrue(colour(region(0, share: .shared, pages: 1), [.highlightExecutable, .highlightChanged, .highlightPrivate]) == nil)
        XCTAssertEqual(colour(region(0, share: .shared, pages: 1, dirtied: 1, file: "/a"), [.highlightChanged]), .changed, "the pages of a file")
        XCTAssertTrue(ProcessMemoryLine(region: every, page: 1).row([.highlightChanged]).spoken.hasSuffix(", changed"))
    }

    func testTheStatusLine() {
        func state(_ all: [MemoryRegion], isWhole: Bool = true) -> ProcessMemoryState { ProcessMemoryState(MemoryMapReading(all, isWhole: isWhole), page: 16_384) }
        let some = [region(0, 1_024 * M, pages: 64), region(1 << 40, 200 * M, pages: 64), region(0x1_8000_0000, 1 << 34, rights: 1, share: .empty), region(1 << 41, 1 << 40, rights: 0)]
        XCTAssertEqual(state(some).status, "4 regions, 1.2 GB; 2 MB in memory", "without what is only reserved and the shared cache")
        XCTAssertEqual(state([region(0, 2 * M)]).status, "1 region, 2 MB; 0 KB in memory")
        XCTAssertEqual(state(some, isWhole: false).status, "4 regions, 1.2 GB; 2 MB in memory. The reading broke off: there may be more.")
        XCTAssertTrue(state([region(0, .max, pages: .max), region(1, .max, pages: .max)]).status.hasPrefix("2 regions, "), "sums past the largest number")
        let full = state(Array(repeating: region(0), count: MemoryMapReading.most), isWhole: false).status
        XCTAssertTrue(full.hasPrefix("The first \(MemoryMapReading.most.formatted()) regions, ") && full.hasSuffix("There are more; the list ends here."), full)
        XCTAssertEqual([state([]).instead, state([]).status], ["There are no memory regions to display.", ""])
        XCTAssertEqual(ProcessMemoryState.late.instead, "Reading the memory map\u{2026}")
    }

    func testTheOwnStackAndTheOwnFile() throws {
        var here = 0
        let reading = try XCTUnwrap(MemoryMapReading.read(getpid(), onlyFiles: false))
        XCTAssertTrue(reading.isWhole)
        func holds(_ address: UInt64) -> MemoryRegion? { reading.regions.first { $0.address <= address && address - $0.address < $0.size } }
        let stack = withUnsafePointer(to: &here) { holds(UInt64(UInt(bitPattern: $0))) }
        XCTAssertEqual([stack?.kind, stack.map { ProcessMemoryLine.short($0.protection) }], ["Stack", "rw-"])
        XCTAssertGreaterThan(stack?.resident ?? 0, 0)
        let own = try XCTUnwrap(Bundle(for: Self.self).executablePath), name = (own as NSString).lastPathComponent
        XCTAssertTrue(reading.regions.contains { $0.use == .file && $0.canRun && ($0.file?.path as NSString?)?.lastPathComponent == name }, name)
        XCTAssertTrue(reading.regions.contains { $0.use == .heap && ($0.privatePages ?? 0) > 0 })
        XCTAssertTrue(reading.regions.contains { $0.use == .sharedCache })
    }
}

@MainActor
final class ProcessMemoryMapPageTests: XCTestCase {
    private typealias Files = ProcessFilesPageTests
    struct Stage { let r: ProcessFilesPageTests.Rig, map = ProcessFilesPageTests.Answers(MemoryMapReading()) }

    static func stage(_ all: [MemoryRegion], _ page: ProcessPage = .memory) -> Stage {
        let s = Stage(r: Files.Rig())
        s.map.answer = .given(MemoryMapReading(all))
        s.r.page = page
        s.r.answers = { [map = s.map] in $0.memory = { _, _ in map.read() } }
        return s
    }
    private func stage(_ all: [MemoryRegion], _ page: ProcessPage = .memory) -> Stage {
        let s = Self.stage(all, page)
        addTeardownBlock { @MainActor in
            s.map.held = false
            s.r.done()
        }
        return s
    }
    private func seen(_ list: PlainList) -> [String] { list.visible.map(\.id) }
    private func cover(_ s: Stage, _ window: NSWindow, _ isCovered: Bool) {
        s.r.covered = isCovered
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
    }
    private func key(_ letter: String, _ code: UInt16) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil, characters: letter, charactersIgnoringModifiers: letter, isARepeat: false, keyCode: code))
    }
    private let heap = region(0xF000, 0x1000, tag: 1, pages: 1), stack = region(0x1_0000, 0x4000, tag: 30, pages: 1),
                file = region(0x2_0000, 0x4000, rights: 5, share: .copyOnWrite, pages: 1, file: "/opt/example/liba.dylib")

    func testItReadsOnceAndWhenAsked() async throws {
        let s = stage([heap], .general), (model, window) = try await Files.opened(s.r)
        await Files.next(s.r, model)
        XCTAssertEqual(s.map.reads, 0, "another page")
        XCTAssertEqual(model.live.memory.instead, "Reading the memory map\u{2026}")
        model.turn(to: .memory)
        await eventually("at once") { model.live.memory.status == "1 region, 4 KB; \(StatsFormat.bytes(Double(MemoryMapReading.kernelPage))) in memory" && model.memoryReader.isIdle }
        for _ in 0..<3 { await Files.next(s.r, model) }
        XCTAssertEqual(s.map.reads, 1, "not with each look at the program")

        s.map.answer = .given(MemoryMapReading([heap, stack], time: 1))
        XCTAssertTrue(window.performKeyEquivalent(with: try key("r", 15)))
        await eventually("Command-R") { s.map.reads == 2 && model.memoryReader.isIdle }
        XCTAssertEqual(seen(model.memory), ["0xf000", "0x10000"])
        XCTAssertTrue(model.memory.visible.allSatisfy { $0.mark == nil }, "nothing is marked as new")

        s.map.held = true
        model.memoryReader.refresh()
        XCTAssertTrue(model.live.isReadingMemory)
        await eventually("it reads") { s.map.reads == 3 }
        model.memoryReader.refresh()
        model.refreshNow()
        s.map.held = false
        await eventually("done") { !model.live.isReadingMemory && model.memoryReader.isIdle }
        await Files.next(s.r, model)
        XCTAssertEqual(s.map.reads, 3, "pressed again while it reads: the same reading")

        cover(s, window, true)
        cover(s, window, false)
        await eventually("seen again") { s.map.reads == 4 && model.memoryReader.isIdle }
        model.turn(to: .files)
        model.memoryReader.refresh()
        await Files.next(s.r, model)
        XCTAssertEqual(s.map.reads, 4)
        XCTAssertEqual(ProcessPage(stored: "memory"), .memory)
    }

    func testLeftCoveredOrClosedDuringTheWalk() async throws {
        let s = stage([heap])
        s.map.held = true
        XCTAssertTrue(s.r.windows.open(s.r.row) == nil)
        let model = try XCTUnwrap(s.r.windows.model(s.r.row.id))
        await eventually("it reads") { s.map.reads == 1 }
        model.turn(to: .general)
        s.map.held = false
        await eventually("it came back") { model.memoryReader.isIdle }
        XCTAssertTrue(model.memory.rows.isEmpty && !model.live.isReadingMemory, "nobody sees it")
        XCTAssertEqual(s.map.reads, 1)
        s.map.held = true
        model.turn(to: .memory)
        await eventually("again") { s.map.reads == 2 }
        model.turn(to: .general)
        model.turn(to: .memory)
        s.map.held = false
        await eventually("left and back: read anew") { s.map.reads == 3 && model.memoryReader.isIdle && model.memory.rows.count == 1 }

        for step in ["closed", "covered"] {
            let t = stage([heap])
            t.map.held = true
            XCTAssertTrue(t.r.windows.open(t.r.row) == nil)
            await eventually(step) { t.map.reads == 1 }
            let window = try XCTUnwrap(t.r.windows.window(t.r.row.id))
            if step == "covered" {
                cover(t, window, true)
                t.map.held = false
                let covered = try XCTUnwrap(t.r.windows.model(t.r.row.id))
                await eventually("back, covered") { covered.memoryReader.isIdle }
                XCTAssertTrue(covered.memory.rows.isEmpty)
            } else {
                weak var gone = t.r.windows.model(t.r.row.id)
                XCTAssertTrue(gone != nil)
                window.close()
                await eventually("no model is left, though the call has not come back") { gone == nil }
                t.map.held = false
            }
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertEqual(t.map.reads, 1, step)
        }
    }

    func testRefusedAndEnded() async throws {
        let s = stage([heap]), (model, _) = try await Files.opened(s.r)
        s.map.answer = .not(.belongsTo("root"))
        model.memoryReader.refresh()
        await eventually("refused") { model.live.memory.instead == "Not told: it belongs to root" }
        XCTAssertTrue(model.memory.visible.isEmpty)
        s.map.answer = .given(MemoryMapReading([heap, stack]))
        model.memoryReader.refresh()
        await eventually("told") { self.seen(model.memory) == ["0xf000", "0x10000"] && model.live.memory.instead == nil }
        s.map.answer = .not(.ended)
        s.r.fake.look = .ended
        model.memoryReader.refresh()
        await Files.next(s.r, model)
        XCTAssertTrue(model.ended != nil)
        XCTAssertEqual(seen(model.memory), ["0xf000", "0x10000"], "the last list stays")
        let reads = s.map.reads
        model.memoryReader.refresh()
        XCTAssertFalse(model.memoryReader.isAsking)
        model.memory.turn(ProcessMemoryOption.hideFree.rawValue)
        model.memory.turn(ProcessMemoryOption.highlightPrivate.rawValue)
        await eventually("the options still work") { model.memory.visible.first?.kind == .privatePages }
        XCTAssertEqual(s.map.reads, reads)

        let late = stage([heap], .general), (gone, _) = try await Files.opened(late.r)
        late.r.fake.look = .ended
        await Files.next(late.r, gone)
        gone.turn(to: .memory)
        XCTAssertEqual(gone.live.memory.instead, "Not known: it ended before this was read")
    }

    func testOptionsAndTheirRows() async throws {
        let guarded = region(0x1_4000, 0x4000, tag: 30, rights: 0, share: .empty), hole = region(0x1_8000, 0x4000, rights: 0, share: .empty)
        let s = stage([heap, stack, guarded, hole, file]), (model, _) = try await Files.opened(s.r), list = model.memory
        func turn(_ one: ProcessMemoryOption) async {
            list.turn(one.rawValue)
            await eventually(one.rawValue) { model.memoryReader.isIdle }
        }
        XCTAssertEqual(seen(list), ["0xf000", "0x10000", "0x14000", "0x20000"])
        XCTAssertEqual([list.counts.unnamed, list.rows.count], [1, 5], "no row is made for a gap that is not shown")
        XCTAssertEqual(list.hiddenWords, "reserved")
        await turn(.hideFree)
        XCTAssertEqual(seen(list), ["0xf000", "0x10000", "0x14000", "0x1c000", "0x20000"])
        await turn(.hideGuard)
        XCTAssertEqual(seen(list), ["0xf000", "0x10000", "0x1c000", "0x20000"])
        XCTAssertEqual(list.hiddenWords, "reserved or guard pages")
        await turn(.hideReserved)
        XCTAssertEqual(seen(list), ["0xf000", "0x10000", "0x18000", "0x1c000", "0x20000"])
        await turn(.hideFree)
        XCTAssertEqual(list.rows.count, 5, "gone, not only hidden")
        await turn(.highlightExecutable)
        XCTAssertEqual(list.visible.compactMap(\.kind), [.executable])
        XCTAssertEqual(s.map.reads, 1, "no option reads")
        XCTAssertEqual(s.r.kept["memory"]?.turned, ["hideGuard", "hideReserved", "highlightExecutable"])
        XCTAssertTrue(PlainListView.options(list).items.allSatisfy { $0.toolTip?.isEmpty == false })
    }

    func testTheFilterFindsAnAddress() async throws {
        XCTAssertEqual(PlainListPast.address("0x104df1234"), 0x1_04DF_1234)
        XCTAssertEqual(PlainListPast.address("104df1234"), 0x1_04DF_1234)
        XCTAssertEqual(PlainListPast.address("0XFFFFFFFFFFFFFFFF"), .max)
        for word in ["1234567", "0x", "0x1ffffffffffffffff", "104dg1234", "", "-12345678", "0x-1"] { XCTAssertTrue(PlainListPast.address(word) == nil, word) }

        let low = region(0x1_04DF_0000, 0x4000, tag: 1), high = region(0x1_04E0_0000, 0x4000, tag: 30)
        let s = stage([low, high, file]), (model, _) = try await Files.opened(s.r), list = model.memory
        for (text, wanted) in [("0x104df1234", ["0x104df0000"]), ("104df1234", ["0x104df0000"]), ("0x104df0000", ["0x104df0000"]), ("0x104df3fff", ["0x104df0000"]),
                               ("0x104df4000", []), ("104df4000", []), ("0x1ffffffffffffffff", []), ("0x104d", ["0x104df0000"]), ("stack", ["0x104e00000"]), ("liba", ["0x20000"]),
                               ("r-x", ["0x20000"]), ("0x104df1234 stack", []), ("0x104df1234 heap", ["0x104df0000"])] as [(String, [String])] {
            list.filter = text
            XCTAssertEqual(seen(list), wanted, text)
        }
    }

    func testTheRowsTheirOrderAndMenu() async throws {
        let s = stage([heap, stack, file]), (model, window) = try await Files.opened(s.r), list = model.memory
        await Files.settle(window)
        let table = try XCTUnwrap(Files.views(PlainListTable.self, in: window.contentView).first), controller = try XCTUnwrap(table.delegate as? PlainListController)
        XCTAssertEqual(table.tableColumns.map(\.headerCell.stringValue), ["Base address \u{2191}", "Type", "Size", "Protection", "Use", "Resident", "Private", "Shared"])
        XCTAssertEqual(controller.columnMenu().items.map(\.title).suffix(5), ["Dirty", "Swapped", "Greatest protection", "", "Usual Columns"])
        XCTAssertTrue(list.columns.allSatisfy { !$0.hint.isEmpty })
        XCTAssertEqual(seen(list), ["0xf000", "0x10000", "0x20000"], "by the number, not by the letters")
        list.click("address")
        XCTAssertEqual(seen(list), ["0x20000", "0x10000", "0xf000"])
        await Files.settle(window)
        let menu = controller.menu(row: 0, column: 0)
        XCTAssertEqual(menu.items.map(\.title), ["Show in Finder", "Copy Address", "Copy Path", "", "Copy", "Copy \"Base address\"", "Copy All", "", "Sort By", "Columns"])
        XCTAssertTrue(menu.items.prefix(3).allSatisfy(\.isEnabled))
        XCTAssertEqual(controller.menu(row: 1, column: 0).items.prefix(3).map(\.isEnabled), [false, true, false], "a stack has no file")
        XCTAssertEqual(list.copying.map { $0.text(list.visible[0]) }, ["0x20000", "/opt/example/liba.dylib"])
        XCTAssertEqual((table.rowView(atRow: 1, makeIfNecessary: true) as? ProcessRowView)?.accessibilityLabel(), "Stack, 16 KB, readable and writable, at 0x10000")

        list.selection = ["0x10000", "0x20000"]
        s.map.answer = .given(MemoryMapReading([region(0x1000, tag: 2), heap, stack], time: 1))
        model.memoryReader.refresh()
        await eventually("read") { list.rows.count == 3 && list.rows.first?.id == "0x1000" && model.memoryReader.isIdle }
        XCTAssertEqual(list.selection, ["0x10000"], "by address; one that is gone is not chosen")
        await Files.settle(window)
        XCTAssertEqual(table.selectedRowIndexes.map { seen(list)[$0] }, ["0x10000"])
    }

    /// Thousands of rows are filtered and ordered beside the main thread; what was asked last is what is shown.
    func testManyRowsDoNotHoldTheMainThread() async throws {
        let count = PlainList.mostAtOnce + 500
        let all = (0..<UInt64(count)).map { region(0x1_0000_0000 + $0 * 0x8000, 0x4000, tag: $0 % 2 == 0 ? 1 : 30, pages: 1) }
        let s = stage(all), (model, _) = try await Files.opened(s.r), list = model.memory
        XCTAssertEqual(list.visible.count, count)
        list.filter = "stack"
        XCTAssertTrue(list.isArranging)
        XCTAssertEqual(list.visible.count, count, "not yet")
        list.filter = "heap"
        await eventually("the last one") { !list.isArranging }
        XCTAssertEqual([list.visible.count, list.counts.fits], [count / 2, count / 2])
        XCTAssertTrue(list.visible.allSatisfy { $0.cells[1].text == "MALLOC" })
        list.set(sort: .init(column: "address", ascending: false))
        list.show(ProcessMemoryRows(MemoryMapReading(Array(all.prefix(count - 100))), page: 1, [.hideFree]).rows)
        await eventually("rows that came meanwhile") { !list.isArranging }
        XCTAssertEqual(list.visible.count, count / 2 - 50)
        XCTAssertEqual(list.visible.last?.id, "0x100000000")
        list.filter = ""
        list.empty()
        XCTAssertTrue(list.visible.isEmpty, "at once")
        await eventually("and it stays so") { !list.isArranging }
        XCTAssertTrue(list.visible.isEmpty)
    }

    func testAllFitsAtEachSize() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for (size, still) in [(0.7, false), (0.85, true), (1, false), (1.45, true)] as [(CGFloat, Bool)] {
            ThemeRuntime.scale = size
            var all = [region(0x7FFF_0000_0000, 1_023 * M, tag: 2, pages: 65_472), region(0x7FFF_7000_0000, 1_023 * M, share: .shared, pages: 65_472, file: "/opt/example/a/very/long/path/to/a/file/that/does/not/fit.dylib")]
            for n in UInt64(0)..<80 { all.append(region(0x7FFF_F000_0000 + n * 0x10_000, tag: 30)) }
            let s = stage(all), (model, window) = try await Files.opened(s.r)
            window.contentView = NSHostingView(rootView: ProcessDetailView(model: model).environment(\._accessibilityReduceMotion, still))
            let least = ProcessDetailWindows.contentMinSize(scale: size), tabs = NSHostingView(rootView: ProcessTabStrip(model: model)).fittingSize.width
            print("TABS at \(size): \(tabs) of \(least.width)")
            XCTAssertLessThanOrEqual(tabs, least.width, "all eight tabs at \(size)")
            for smallest in [false, true] {
                if smallest { window.setContentSize(least) }
                await Files.settle(window)
                let table = try XCTUnwrap(Files.views(PlainListTable.self, in: window.contentView).first), clip = try XCTUnwrap(table.enclosingScrollView?.contentView)
                XCTAssertEqual(table.tableColumns.map(\.width).reduce(0, +), clip.bounds.width, accuracy: 1, "no horizontal scroller at \(size)")
                XCTAssertEqual(table.numberOfRows, 82)
                for row in [0, 1, 81] {
                    for column in [0, 2, 3, 5, 6, 7] {
                        let cell = try XCTUnwrap(table.view(atColumn: column, row: row, makeIfNecessary: true) as? PlainListCellView)
                        cell.layoutSubtreeIfNeeded()
                        XCTAssertLessThanOrEqual(cell.label.intrinsicContentSize.width, cell.label.frame.width + 1, "\(cell.label.stringValue) at \(size)")
                    }
                }
            }
            for column in ProcessMemoryColumn.all {
                XCTAssertLessThanOrEqual(ProcessHeaderCell.text(column.title + " \u{2193}", isOn: true).size().width, sz(column.width) - sz(12), "\(column.title) with its arrow at \(size)")
            }
            s.r.done()
        }
    }
}
