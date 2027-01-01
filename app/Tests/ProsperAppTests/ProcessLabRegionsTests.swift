import AppKit
import Darwin
import ProsperClipboard
import ProsperCore
import StatsCore
import SwiftUI
import XCTest
@testable import ProcessMemoryCore
@testable import ProsperApp

/// #3446: the window of the memory regions over a made-up tool and a made-up map, in a window that is never on screen.
@MainActor
final class ProcessLabRegionsTests: XCTestCase {
    private typealias Known = StatsCore.MemoryRegion
    private static let game = "/Applications/Game.app/Contents/MacOS/Game", lib = "/opt/lib/libone.dylib"

    private static func tool(_ start: UInt64, _ size: UInt64, _ rights: Int32 = 3, tag: UInt32 = 2) -> MachRegion {
        MachRegion(memory: ProcessMemoryCore.MemoryRegion(start: start, size: size), protection: rights, tag: tag)
    }
    private static func known(_ start: UInt64, _ size: UInt64, _ rights: UInt32 = 3, most: UInt32 = 7, tag: UInt32 = 2, file: String? = nil) -> Known {
        var one = Known(address: start, size: size, protection: rights, mostProtection: most, file: file.map { Known.File(path: $0) })
        one.tag = tag
        return one
    }
    /// The code and the data of the game, a heap, a library, and a guard that nobody can read.
    private static let regions = [tool(0x1_0000_0000, 0x8000, 5, tag: 0), tool(0x1_0000_8000, 0x4000, 3, tag: 0), tool(0x1_2000_0000, 0x10_0000), tool(0x1_4000_0000, 0x4000, 1, tag: 0)]
    private static let map = [known(0x1_0000_0000, 0x8000, 5, most: 5, tag: 0, file: game), known(0x1_0000_8000, 0x4000, 3, most: 3, tag: 0, file: game),
                              known(0x1_1000_0000, 0x4000, 0, most: 0, tag: 31), known(0x1_2000_0000, 0x10_0000), known(0x1_4000_0000, 0x4000, 1, most: 1, tag: 0, file: lib)]

    private final class Hands: @unchecked Sendable {       // on the main thread only
        var isCovered = false, isHeld = false, now = 100.0, blocks: [@Sendable () -> Void] = []
        var beats: [() -> LabSessionRig.Beat?] = [], shown: [URL] = [], disk: Set<String> = [], presented = 0, mapped = 0
        var map: MemoryMapReading?
        var ticks: [LabSessionRig.Beat] { beats.compactMap { $0() } }
        func step() { if !blocks.isEmpty { blocks.removeFirst()() } }
    }
    private struct Stage {
        let rig: LabSessionRig, model: ProcessLabRegions, held: ProcessLabRegionsWindow, window: NSWindow, hands: Hands
    }

    private static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }
    private static func page(_ regions: [MachRegion], of all: [MachRegion]? = nil, count: Int? = nil, isWhole: Bool = true) -> LabMadeUpTool.Answer {
        .success(.regions(MachMap(regions: regions, isWhole: isWhole), bytes: (all ?? regions).reduce(0) { $0 + $1.memory.size }, count: count ?? (all ?? regions).count))
    }

    private func make(_ rig: LabSessionRig, _ hands: Hands) -> ProcessLabRegionsWindow {
        hands.map = MemoryMapReading(Self.map)
        let clock = ProcessLabClock(every: { seconds, body in
            let beat = LabSessionRig.Beat(seconds, true, body)
            hands.beats.append { [weak beat] in beat }
            return beat
        }, once: { seconds, body in LabSessionRig.Beat(seconds, false, body) })
        let model = ProcessLabRegions(session: rig.session, clock: clock, now: { hands.now }, run: { hands.isHeld ? hands.blocks.append($0) : $0() }, map: { _, _ in
            hands.mapped += 1
            return hands.map
        })
        model.isOnDisk = { hands.disk.contains($0) }
        model.reveal = { hands.shown.append($0) }
        let held = ProcessLabRegionsWindow(model)
        held.present = { _ in hands.presented += 1 }
        held.rememberFrame = { _ in }
        held.isCovered = { _ in hands.isCovered }
        return held
    }
    /// `reads`: the first read is answered.
    private func stage(size: NSSize? = nil, reads: Bool = true) async throws -> Stage {
        _ = ThemeStore.shared
        let rig = LabSessionRig(keepsRegions: true), hands = Hands()
        await rig.open()
        let held = make(rig, hands)
        held.show()
        let window = try XCTUnwrap(held.window)
        window.setContentSize(size ?? ProcessLabRegionsView.usualSize(scale: ThemeRuntime.scale))
        addTeardownBlock { @MainActor in held.close() }
        let s = Stage(rig: rig, model: held.model, held: held, window: window, hands: hands)
        await draw(s)
        if reads { await give(s, Self.regions) }
        return s
    }
    private func draw(_ s: Stage) async {
        for _ in 0..<4 {
            s.window.contentView?.layoutSubtreeIfNeeded()
            await s.rig.settle()
        }
    }
    private func give(_ s: Stage, _ regions: [MachRegion]) async {
        s.rig.tool.answer(Self.page(regions))
        await draw(s)
    }
    private func beat(_ s: Stage) async {
        s.hands.now += 1
        s.hands.ticks.forEach { $0.body() }
        await draw(s)
    }
    private func again(_ s: Stage, _ regions: [MachRegion], _ map: [Known]? = nil) async {
        if let map { s.hands.map = MemoryMapReading(map) }
        await beat(s)
        await give(s, regions)
    }
    private func cover(_ s: Stage, _ isCovered: Bool) async {
        s.hands.isCovered = isCovered
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: s.window)
        await draw(s)
    }
    private func pane(_ s: Stage) throws -> ProcessLabRegionsPane { try XCTUnwrap(Self.views(ProcessLabRegionsPane.self, in: s.window.contentView).first) }
    private func starts(_ s: Stage) -> [UInt64] { s.model.shown?.rows.map(\.start) ?? [] }
    private func text(_ s: Stage, _ row: Int, _ column: ProcessLabRegionColumn) throws -> NSTextField {
        let pane = try pane(s), at = try XCTUnwrap(ProcessLabRegionColumn.allCases.firstIndex(of: column))
        _ = try XCTUnwrap(row < pane.table.numberOfRows ? row : nil, "no row \(row) of \(pane.table.numberOfRows)")
        return try XCTUnwrap(pane.table.view(atColumn: at, row: row, makeIfNecessary: true) as? ProcessLabHitCell).label
    }
    /// The rows that stand on the screen by themselves, not because a test asked for them, and can be seen.
    private func drawn(_ s: Stage) throws -> [Int] {
        var rows: [Int] = []
        try pane(s).table.enumerateAvailableRowViews { view, row in if view.alphaValue == 1 { rows.append(row) } }
        return rows.sorted()
    }
    private var sum: (ProcessLabRegions) -> String? { { model in model.shown.map(model.words.sum) } }

    // MARK: what a row says

    func testARegionSaysWhereItLiesWhatMayBeDoneAndWhichFileItIs() async throws {
        let s = try await stage()
        XCTAssertEqual(s.rig.tool.asked, [.regions(.all, from: 0)])
        XCTAssertEqual(starts(s), [0x1_0000_0000, 0x1_0000_8000, 0x1_1000_0000, 0x1_2000_0000, 0x1_4000_0000], "the guard too, and no gap")
        XCTAssertEqual(try drawn(s), [0, 1, 2, 3, 4])
        let code = try ProcessLabRegionColumn.allCases.map { try text(s, 0, $0).stringValue }
        XCTAssertEqual(code, ["0x100000000", "0x100007FFF", s.model.words.size(0x8000), "r-x", "r-x", "Mapped file", "Game"])
        XCTAssertEqual(try text(s, 0, .file).toolTip, Self.game)
        XCTAssertEqual(try text(s, 0, .rights).toolTip, "readable and executable")
        XCTAssertEqual(try text(s, 1, .rights).stringValue, "rw-")
        XCTAssertEqual([try text(s, 2, .kind).stringValue, try text(s, 2, .rights).stringValue, try text(s, 2, .most).stringValue], ["Guard", "---", "---"])
        XCTAssertEqual([try text(s, 3, .kind).stringValue, try text(s, 3, .most).stringValue, try text(s, 3, .file).stringValue], ["MALLOC_SMALL", "rwx", "\u{2013}"])
        XCTAssertEqual(sum(s.model), "5 regions, 1.1 MB")
    }

    func testWithoutTheMapTheRegionsOfTheToolStand() async throws {
        let s = try await stage(reads: false)
        s.hands.map = nil
        await give(s, Self.regions)
        XCTAssertEqual(starts(s).count, 4)
        XCTAssertEqual([try text(s, 0, .most).stringValue, try text(s, 0, .file).stringValue], ["\u{2013}", "\u{2013}"])
        XCTAssertTrue(sum(s.model)?.contains("macOS did not tell files and greatest rights") == true)
    }

    /// The kernel tells one line for the whole shared cache; the tool names its parts.
    func testThePartsOfTheSharedCacheDoNotTakeTheRightsOfTheWhole() throws {
        let cache = Self.known(0x1_8000_0000, 0x1000_0000, 5, most: 7, tag: 32)
        let list = ProcessLabRegionList.of([Self.tool(0x1_8000_0000, 0x4000, 5, tag: 33), Self.tool(0x1_8000_4000, 0x4000, 1, tag: 0)], isWhole: true, MemoryMapReading([cache]))
        XCTAssertEqual(list.rows.map(\.kind), ["Shared cache", "Shared cache"])
        XCTAssertTrue(list.rows.allSatisfy { $0.most == nil })
        // A region at the end of the address space, and one that the program changed between the two reads.
        let end = ProcessLabRegionList.of([Self.tool(.max - 0xFFF, 0x4000), Self.tool(0x5000, 0x1000)], isWhole: true, MemoryMapReading([Self.known(0x4000, 0x4000, 0, most: 3)]))
        XCTAssertEqual(end.rows.map(\.last), [0x5FFF, .max])
        XCTAssertEqual(end.rows.count, 2, "what the tool could read is not there a second time")
    }

    // MARK: when it reads

    func testNothingIsReadWhileCoveredAndItReadsOnceASecond() async throws {
        let s = try await stage()
        XCTAssertEqual(s.hands.ticks.map(\.seconds), [1])
        await cover(s, true)
        XCTAssertEqual(s.hands.ticks.count, 0, "no timer runs")
        let asked = s.rig.tool.asked.count
        s.hands.now += 60
        s.model.filter = "game"
        await draw(s)
        XCTAssertEqual(s.rig.tool.asked.count, asked)
        await cover(s, false)
        XCTAssertEqual(s.rig.tool.asked.count, asked + 1, "at once when it can be seen again")
        XCTAssertEqual(s.hands.ticks.count, 1)
        // Covered while the answer is on its way: it asks for no more pages and shows nothing of it.
        await cover(s, true)
        s.rig.tool.answer(Self.page([Self.tool(0x1000, 0x1000)], count: 2_000))
        await draw(s)
        XCTAssertEqual(s.rig.tool.open.count, 0)
        XCTAssertEqual(s.model.shown?.all, 5)
        s.hands.now += 1
        await cover(s, false)
        XCTAssertEqual(s.rig.tool.open.count, 1)
    }

    func testOneReadAtATime() async throws {
        let s = try await stage(reads: false)
        XCTAssertEqual(s.model.instead, "Reading\u{2026}")
        for _ in 0..<3 { await beat(s) }
        XCTAssertEqual(s.rig.tool.asked.count, 1)
        s.hands.isHeld = true
        await give(s, Self.regions)
        for _ in 0..<3 { await beat(s) }
        XCTAssertEqual(s.rig.tool.asked.count, 1, "the map is still being read")
        s.hands.isHeld = false
        while !s.hands.blocks.isEmpty { s.hands.step(); await draw(s) }
        XCTAssertEqual(starts(s).count, 5)
        await beat(s)
        XCTAssertEqual(s.rig.tool.asked.count, 2)
        XCTAssertEqual(s.rig.tool.mostOpen, 1)
    }

    /// A map that takes half a second is not read each second; the list of the tool is.
    func testAMapThatTakesLongRestsTenTimesAsLong() async throws {
        let s = try await stage(reads: false)
        s.hands.map = MemoryMapReading(Self.map, cost: 0.5)
        await give(s, Self.regions)
        for _ in 0..<4 { await again(s, [Self.tool(0x5000_0000, 0x4000)] + Self.regions) }
        XCTAssertEqual(s.hands.mapped, 1)
        XCTAssertEqual(starts(s).count, 6, "the new region is there at once")
        XCTAssertEqual([try text(s, 0, .most).stringValue, try text(s, 1, .file).stringValue], ["\u{2013}", "Game"])
        await again(s, Self.regions)
        XCTAssertEqual(s.hands.mapped, 2)
    }

    func testTheRestOfALongListIsAskedFor() async throws {
        let s = try await stage(reads: false), all = (0..<5).map { Self.tool(0x1_0000_0000 + UInt64($0) * 0x1_0000, 0x4000) }
        s.hands.map = MemoryMapReading([])
        s.rig.tool.answer(Self.page(Array(all[0..<2]), of: all))
        await draw(s)
        XCTAssertTrue(s.model.shown == nil, "not before all of it is there")
        guard s.rig.tool.open.count == 1 else { return XCTFail("the rest was not asked for") }
        s.rig.tool.answer(Self.page(Array(all[2..<4]), of: all))
        await draw(s)
        s.rig.tool.answer(Self.page([all[4]], of: all))
        await draw(s)
        XCTAssertEqual(s.rig.tool.asked, [.regions(.all, from: 0), .regions(.all, from: 2), .regions(.all, from: 4)])
        XCTAssertEqual(starts(s), all.map(\.memory.start))
        // The list becomes shorter each time: it begins anew three times, then shows what it has and says so.
        await beat(s)
        for _ in 0...3 {
            XCTAssertEqual(starts(s).count, 5, "not before it is over")
            s.rig.tool.answer(Self.page(Array(all[0..<2]), of: all))
            await draw(s)
            s.rig.tool.answer(Self.page([], count: 5))
            await draw(s)
        }
        XCTAssertEqual(starts(s).count, 2)
        XCTAssertTrue(sum(s.model)?.contains("There may be more") == true)
        XCTAssertEqual(s.rig.tool.open.count, 0)
    }

    // MARK: a new reading

    func testTheSelectionStaysAndOnlyChangedRowsAreWritten() async throws {
        let s = try await stage(), pane = try pane(s)
        pane.table.selectRowIndexes([1, 3], byExtendingSelection: false)
        let made = pane.made, turn = s.model.shown?.turn
        await again(s, Self.regions)
        XCTAssertEqual(s.model.shown?.turn, turn, "the same list is not given out again")
        // The heap may be run now.
        var other = Self.regions
        other[2] = Self.tool(0x1_2000_0000, 0x10_0000, 7)
        await again(s, other)
        XCTAssertEqual(try text(s, 3, .rights).stringValue, "rwx")
        XCTAssertEqual([pane.written, pane.made], [1, made])
        XCTAssertEqual(pane.table.selectedRowIndexes, [1, 3])
        // A region comes before them: the same regions are chosen, at other places.
        await again(s, [Self.tool(0x5000_0000, 0x4000)] + other)
        XCTAssertEqual(try drawn(s), [0, 1, 2, 3, 4, 5])
        XCTAssertEqual(pane.table.selectedRowIndexes, [2, 4])
        XCTAssertEqual(try text(s, 0, .start).stringValue, "0x50000000")
        await again(s, [other[0], other[2]], [Self.map[0], Self.map[3]])
        XCTAssertEqual(starts(s), [0x1_0000_0000, 0x1_2000_0000])
        XCTAssertEqual(pane.table.selectedRowIndexes, [1], "one of the two is gone")
        XCTAssertEqual(pane.table.numberOfRows, 2)
    }

    func testTheFirstRowOnScreenStaysWhereItIs() async throws {
        let s = try await stage(reads: false), pane = try pane(s), all = (0..<500).map { Self.tool(0x1_0000_0000 + UInt64($0) * 0x1_0000, 0x4000) }
        s.hands.map = MemoryMapReading([])
        await give(s, all)
        pane.table.scrollRowToVisible(0)
        pane.scroll.contentView.scroll(to: NSPoint(x: 0, y: pane.table.rect(ofRow: 200).minY + 3))
        await draw(s)
        func top() -> CGFloat? { s.model.shown?.places[all[210].memory.start].map { pane.table.rect(ofRow: $0).minY - pane.scroll.contentView.bounds.minY } }
        let before = try XCTUnwrap(top())
        await again(s, (0..<20).map { Self.tool(0x1000_0000 + UInt64($0) * 0x1_0000, 0x4000) } + all)
        XCTAssertEqual(try XCTUnwrap(top()), before, accuracy: 1)
    }

    // MARK: the filter and the order

    func testWhatIsHiddenIsCounted() async throws {
        let s = try await stage()
        s.model.filter = "MAPPED one"
        await draw(s)
        XCTAssertEqual(starts(s), [0x1_4000_0000], "every word, in kind or file")
        XCTAssertEqual(sum(s.model), "1 of 5 regions, \(s.model.words.size(0x4000)) of 1.1 MB. 4 hidden by the filter.")
        s.model.filter = ""
        for (one, want) in [(ProcessLabRegionQuery.Switch.writable, 2), (.executable, 1), (.file, 3)] {
            s.model.turn(one)
            await draw(s)
            XCTAssertEqual(starts(s).count, want, one.rawValue)
            XCTAssertEqual(s.model.shown?.hidden, 5 - want)
            s.model.turn(one)
        }
        s.model.turn(.writable)
        s.model.turn(.file)
        await draw(s)
        XCTAssertEqual(starts(s), [0x1_0000_8000], "both ticks")
        s.model.filter = "nothing has this"
        await draw(s)
        XCTAssertEqual(s.model.instead, "No region fits this filter.")
        XCTAssertTrue(sum(s.model)?.contains("5 hidden") == true)
        s.model.emptyFilters()
        await draw(s)
        XCTAssertEqual(starts(s).count, 5)
    }

    func testAnAddressFindsItsRegionUpToTheLastByte() async throws {
        let s = try await stage()
        for (typed, want) in [("0x100008000", [0x1_0000_8000]), ("10000BFFF", [0x1_0000_8000]), ("0x10000C000", []), ("0x100007FFF", [0x1_0000_0000])] as [(String, [UInt64])] {
            s.model.address = typed
            await draw(s)
            XCTAssertEqual(starts(s), want, typed)
        }
        s.model.address = "0x10000C000"
        await draw(s)
        XCTAssertEqual(s.model.instead, "No region holds this address.")
        s.model.address = "0xZZ"
        await draw(s)
        XCTAssertEqual(starts(s).count, 5, "what cannot be read hides nothing")
        guard case .failure(let fault)? = s.model.typedAddress else { return XCTFail("no word about it") }
        XCTAssertFalse(fault.words.isEmpty)
        s.model.libraries = { PlaceLibraries([PlaceEntry(name: "Game", path: Self.game, start: 0x1_0000_0000, size: 0xC000, isProgram: true)], number: 1) }
        s.model.address = "Game+8000"
        await draw(s)
        XCTAssertEqual(starts(s), [0x1_0000_8000])
    }

    func testItIsSortedByEveryColumn() async throws {
        let s = try await stage(), pane = try pane(s)
        let up: [ProcessLabRegionColumn: [Int]] = [.start: [0, 1, 2, 3, 4], .last: [0, 1, 2, 3, 4], .size: [1, 2, 4, 0, 3], .rights: [2, 4, 1, 3, 0], .most: [2, 4, 1, 0, 3],
                                                    .kind: [2, 3, 0, 1, 4], .file: [0, 1, 4, 2, 3]]
        let all = starts(s)
        guard all.count == 5 else { return XCTFail("five regions") }
        pane.table.selectRowIndexes([3], byExtendingSelection: false)
        for column in ProcessLabRegionColumn.allCases {
            let header = try XCTUnwrap(pane.table.tableColumn(withIdentifier: .init(column.rawValue)))
            if s.model.sort.column != column { pane.tableView(pane.table, didClick: header) }
            await draw(s)
            XCTAssertEqual(starts(s), up[column]?.map { all[$0] }, column.rawValue)
            XCTAssertEqual(header.headerCell.stringValue, column.rawValue + " \u{2191}")
            XCTAssertEqual(pane.table.selectedRowIndexes.compactMap { s.model.shown?.rows[$0].start }, [all[3]], "the same region stays chosen")
        }
        pane.tableView(pane.table, didClick: try XCTUnwrap(pane.table.tableColumn(withIdentifier: .init("File"))))
        await draw(s)
        XCTAssertEqual(starts(s), [4, 0, 1, 2, 3].map { all[$0] }, "those without a file last, whichever way")
    }

    /// Typed while the list is being made: the newest filter is the one that stands at the end.
    func testTheNewestFilterWins() async throws {
        let s = try await stage()
        s.hands.isHeld = true
        for text in ["g", "ga", "game"] { s.model.filter = text }
        XCTAssertEqual(s.hands.blocks.count, 1, "one at a time")
        while !s.hands.blocks.isEmpty { s.hands.step(); await draw(s) }
        XCTAssertEqual(s.model.shown?.query.words, ["game"])
        XCTAssertEqual(starts(s).count, 2)
    }

    // MARK: the end

    func testNothingStaysOfAProgramThatIsGone() async throws {
        let s = try await stage(), pane = try pane(s)
        await s.rig.say(.over(MemoryOver(.ended, "The program ended.")))
        await draw(s)
        XCTAssertEqual([starts(s).count, pane.table.numberOfRows, s.hands.ticks.count], [0, 0, 0])
        XCTAssertEqual(s.model.instead, "The program has ended.")
        // Refused at the question.
        s.rig.session.open(LabSessionRig.program(8, name: "Other"))
        await s.rig.say(.over(MemoryOver(.refused, "You did not allow it.")))
        await draw(s)
        XCTAssertEqual(s.model.instead, "The program was not opened.")
        // Closed by the person.
        await s.rig.open(LabSessionRig.program(9, name: "Third"))
        await draw(s)
        XCTAssertEqual(s.model.program, "Third")
        await give(s, Self.regions)
        XCTAssertEqual(starts(s).count, 5)
        s.rig.session.close()
        await draw(s)
        XCTAssertEqual(starts(s).count, 0)
        XCTAssertEqual(s.model.instead, "The program was closed.")
        XCTAssertTrue(sum(s.model) == nil)
    }

    func testARefusedReadSaysSoAndTheNextOneIsTried() async throws {
        let s = try await stage()
        await beat(s)
        s.rig.tool.answer(.failure(.busy))
        await draw(s)
        XCTAssertEqual(starts(s).count, 5, "only late")
        await beat(s)
        s.rig.tool.answer(.failure(.unreadable))
        await draw(s)
        XCTAssertEqual(starts(s).count, 0)
        XCTAssertEqual(s.model.instead, "The memory of this program could not be read.")
        await again(s, Self.regions)
        XCTAssertEqual(starts(s).count, 5)
        XCTAssertEqual(s.model.status, "")
    }

    func testWhatComesLateOfTheProgramBeforeDoesNotCount() async throws {
        let s = try await stage(), old = s.rig.tool
        await beat(s)
        s.hands.isHeld = true
        old.answer(Self.page(Self.regions))
        await draw(s)
        XCTAssertEqual(s.hands.blocks.count, 1)
        await s.rig.open(LabSessionRig.program(8, name: "Other"))
        await draw(s)
        s.hands.isHeld = false
        while !s.hands.blocks.isEmpty { s.hands.step(); await draw(s) }
        XCTAssertEqual(starts(s).count, 0)
        await give(s, [Self.tool(0x1_2000_0000, 0x10_0000)])
        XCTAssertEqual(s.model.program, "Other")
        XCTAssertTrue(starts(s).contains(0x1_2000_0000))
    }

    // MARK: what one can do, and a stranger's texts

    /// The test process's own clipboard, never that of the person.
    private var clipboard: String? { Pasteboard.general.string(forType: .string) }
    private func item(_ s: Stage, _ row: Int, _ title: String) throws -> ProcessMenuItem? {
        try pane(s).menu(row: row).items.first { $0.title == title } as? ProcessMenuItem
    }

    func testACopyIsConcealedAndHoldsTheRowsOfThePress() async throws {
        let s = try await stage(), pane = try pane(s)
        addTeardownBlock { @MainActor in _ = Pasteboard.general.clearContents() }
        pane.table.selectRowIndexes([0, 3], byExtendingSelection: false)
        let menu = pane.menu(row: 0)
        await again(s, [Self.tool(0x5000_0000, 0x4000)] + Self.regions)
        Pasteboard.general.clearContents()
        (menu.items.first { $0.title == "Copy" } as? ProcessMenuItem)?.press()
        for _ in 0..<2_000 where clipboard == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(clipboard, "0x100000000\t0x100007FFF\t32768\tr-x\tr-x\tMapped file\t\(Self.game)\n0x120000000\t0x1200FFFFF\t1048576\trw-\trwx\tMALLOC_SMALL\t")
        XCTAssertTrue(Pasteboard.general.types?.contains(NSPasteboard.PasteboardType(ClipboardCapture.concealedMarker)) == true)
        let row = try XCTUnwrap(s.model.shown?.rows.first)
        await s.model.copy(Array(repeating: row, count: ProcessLabRegions.mostCopied + 1), of: 12_345)?.value
        XCTAssertEqual(clipboard?.split(separator: "\n").count, ProcessLabRegions.mostCopied)
        XCTAssertEqual(s.model.note, "Copied 10,000 of 12,345.")
    }

    func testTheMenuOffersWhatCanBeDone() async throws {
        let s = try await stage()
        XCTAssertEqual(try pane(s).menu(row: 0).items.filter { !$0.isSeparatorItem }.map(\.title), ["Copy", "Search Only Here", "Show in Finder"], "no bytes until there is a window for them")
        XCTAssertFalse(try XCTUnwrap(item(s, 0, "Show in Finder")).isEnabled, "no file stands there")
        s.hands.disk = [Self.game]
        try item(s, 0, "Show in Finder")?.press()
        XCTAssertEqual(s.hands.shown.map(\.path), [Self.game])
        XCTAssertFalse(try XCTUnwrap(item(s, 3, "Show in Finder")).isEnabled)
        var went: [UInt64] = []
        s.model.showBytes = { went.append($0) }
        try item(s, 3, "Show Bytes")?.press()
        XCTAssertEqual(went, [0x1_2000_0000])
        // #3481
        s.model.showCode = { went.append($0) }
        XCTAssertFalse(try XCTUnwrap(item(s, 3, "Show Code Here")).isEnabled, "a heap runs no code")
        try item(s, 0, "Show Code Here")?.press()
        XCTAssertEqual(went, [0x1_2000_0000, 0x1_0000_0000])
        // #3502
        s.model.showPicture = { went.append($0) }
        try item(s, 3, "Show as a Picture")?.press()
        XCTAssertEqual(went.last, 0x1_2000_0000)
        try pane(s).table.selectRowIndexes([0, 1], byExtendingSelection: false)
        XCTAssertFalse(try XCTUnwrap(item(s, 0, "Show Bytes")).isEnabled, "of one region")
        // #3531
        var saved: [[ClosedRange<UInt64>]] = []
        s.model.saveMemory = { saved.append($0) }
        try item(s, 0, "Save Memory\u{2026}")?.press()
        let two = try XCTUnwrap(s.model.shown).rows.prefix(2).map { $0.start...$0.last }
        XCTAssertEqual(saved, [two], "all that are selected")
        XCTAssertEqual(two.count, 2)
        // #3532: both write, so both need the yes.
        s.model.loadMemory = {}
        s.model.fillMemory = { _ in }
        for title in ["Load Saved Memory\u{2026}", "Fill Memory\u{2026}"] {
            XCTAssertFalse(try XCTUnwrap(item(s, 0, title)).isEnabled, title)
            XCTAssertEqual(try item(s, 0, title)?.toolTip, ProcessLabLargeWrite.needsRight)
        }
    }

    func testTheTextsOfAStrangerAreCleanedAndPrintedNowhere() async throws {
        let sign = "\u{202E}", path = "/opt/\(sign)lib/lib\(sign)\u{7}\none.dylib"
        let s = try await stage(reads: false)
        s.hands.map = MemoryMapReading([Self.known(0x1_4000_0000, 0x4000, 1, most: 1, tag: 0, file: path)])
        await give(s, [Self.regions[3]])
        try pane(s).table.selectRowIndexes([0], byExtendingSelection: false)
        let texts = Self.views(NSTextField.self, in: s.window.contentView).flatMap { [$0.stringValue, $0.toolTip ?? ""] } + [s.window.title]
        for text in texts { XCTAssertFalse(text.unicodeScalars.contains { $0.value == 0x202E || $0.value < 0x20 }, String(text.prefix(80))) }
        XCTAssertTrue(texts.contains("lib one.dylib"), "\(texts.count) texts")
        XCTAssertEqual("\(try XCTUnwrap(s.model.shown))", "ProcessLabRegionsShown")
        XCTAssertEqual("\(try XCTUnwrap(s.model.shown?.rows.first))", "ProcessLabRegion")
        XCTAssertEqual(s.window.title, "Memory Regions")
    }

    // MARK: the window

    func testTheWindowOpensFromTheLabAndFillsItsSearchPanel() async throws {
        _ = ThemeStore.shared
        let rig = LabSessionRig(), hands = Hands()
        let model = ProcessLabModel(session: rig.session, picker: LabRig([]).picker, icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil })
        let lab = ProcessLabWindow { model }
        var presented = 0
        lab.present = { _ in presented += 1 }
        lab.rememberFrame = { _ in }
        lab.isCovered = { _ in false }
        lab.quitting = NotificationCenter()
        lab.makeRegions = { _ in self.make(rig, hands) }
        lab.show()
        addTeardownBlock { @MainActor in lab.close() }
        let press = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0, windowNumber: 0, context: nil, characters: "r",
                                                   charactersIgnoringModifiers: "r", isARepeat: false, keyCode: 15))
        XCTAssertFalse(model.key(press), "no program is open")
        await rig.open()
        XCTAssertTrue(model.key(press))
        let first = try XCTUnwrap(lab.regions), window = try XCTUnwrap(first.window)
        XCTAssertFalse(window.isRestorable)
        model.showRegions()
        XCTAssertTrue(lab.regions === first)
        XCTAssertEqual(hands.presented, 2)
        window.contentMinSize = .zero
        AppDelegate.applyThemedWindowSizing([window], scale: 1)
        XCTAssertEqual(window.contentMinSize, NSSize(width: 760, height: 320))
        // Search only here: To is the address behind the last byte, so that the last value is found too.
        let rows = ProcessLabRegionList.of(Self.regions, isWhole: true, MemoryMapReading(Self.map)).rows
        guard rows.count == 5 else { return XCTFail("five regions") }
        first.model.searchOnly(rows[3])
        XCTAssertEqual([rig.session.panel.fields.start, rig.session.panel.fields.end], ["120000000", "120100000"])
        XCTAssertTrue(first.model.note == nil)
        XCTAssertEqual(presented, 2, "the panel comes to the front")
        first.model.searchOnly(rows[0])
        XCTAssertTrue(first.model.note?.contains("only at pages that can be written") == true)
        first.model.searchOnly(rows[2])
        XCTAssertTrue(first.model.note?.contains("cannot read this region") == true)
        await rig.search(3)
        XCTAssertTrue(first.model.whyNotSearch() != nil, "the addresses are those of the search that stands")
        first.model.searchOnly(rows[3])
        XCTAssertEqual(rig.session.panel.fields.start, "110000000")
        first.close()
        XCTAssertTrue(lab.regions == nil)
        model.showRegions()
        let second = try XCTUnwrap(lab.regions)
        lab.close()
        XCTAssertTrue(lab.regions == nil && second.window == nil)
        XCTAssertEqual(hands.ticks.count, 0)
    }

    func testAllFitsIntoTheSmallestWindowInEachTextSize() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [0.85, 1, 1.15] {
            ThemeRuntime.scale = size
            let smallest = ProcessLabRegionsView.smallestSize(scale: size), s = try await stage(size: smallest), page = try XCTUnwrap(s.window.contentView), pane = try pane(s)
            s.model.filter = "game"
            await draw(s)
            XCTAssertEqual(page.bounds.width, smallest.width, accuracy: 0.5)
            XCTAssertEqual(page.bounds.height, smallest.height, accuracy: 0.5)
            XCTAssertGreaterThan(try XCTUnwrap(s.model.filterField?.view).frame.width, 120 * size, "there is room to type")
            let frame = pane.convert(pane.bounds, to: page)
            XCTAssertGreaterThan(frame.height, 120 * size)
            XCTAssertTrue(page.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(frame)")
            for column in pane.table.tableColumns {
                let title = ProcessHeaderCell.text(column.identifier.rawValue + " \u{2193}", isOn: true).size().width.rounded(.up) + sz(12) + 1
                XCTAssertLessThanOrEqual(title, column.minWidth, column.identifier.rawValue)
            }
            let digits = [NSAttributedString.Key.font: ProcessTableLook(generation: 0).digits]
            XCTAssertLessThanOrEqual(("0x7FFFFFFFFFFF" as NSString).size(withAttributes: digits).width.rounded(.up) + sz(12) + 1, pane.table.tableColumns.first?.minWidth ?? 0)
            s.held.close()
        }
    }

    /// 20,000 regions, all of them chosen, every hundredth with other rights, some new ones and some gone.
    func testWhatARefreshOfTwentyThousandRegionsCosts() async throws {
        let s = try await stage(reads: false), pane = try pane(s), clock = ContinuousClock()
        func regions(_ turn: Int) -> [MachRegion] {
            (0..<20_000).filter { ($0 + turn) % 997 != 0 }.map { Self.tool(0x1_0000_0000 + UInt64($0) * 0x1_0000, 0x4000, ($0 + turn) % 100 == 0 ? 7 : 3, tag: UInt32($0 % 90)) }
        }
        let map = MemoryMapReading((0..<20_000).map { Self.known(0x1_0000_0000 + UInt64($0) * 0x1_0000, 0x4000, file: $0 % 3 == 0 ? "/opt/lib/lib\($0 % 700).dylib" : nil) })
        var shown = try XCTUnwrap(ProcessLabRegionsShown.of(.of(regions(0), isWhole: true, map), .init(), .init(), turn: 1, old: nil))
        pane.show(shown)
        var turn = 1
        for isAll in [false, true] {
            if isAll { pane.table.selectAll(nil) } else { pane.table.selectRowIndexes([2, 7], byExtendingSelection: false) }
            var main: [Double] = [], beside: [Double] = []
            for _ in 0..<10 {
                turn += 1
                let raw = regions(turn)
                var new: ProcessLabRegionsShown?
                let work = clock.measure { new = .of(.of(raw, isWhole: true, map), .init(), .init(column: .kind), turn: turn, old: shown) }
                shown = try XCTUnwrap(new)
                let draw = clock.measure {
                    pane.show(shown)
                    pane.layoutSubtreeIfNeeded()
                }
                beside.append(work / .milliseconds(1))
                main.append(draw / .milliseconds(1))
            }
            print("REGIONS 20000, \(isAll ? "all" : "two") chosen: main thread median \(main.sorted()[5]) ms, most \(main.max() ?? 0) ms; beside it median \(beside.sorted()[5]) ms")
        }
        XCTAssertEqual(pane.table.numberOfRows, shown.rows.count)
        XCTAssertGreaterThan(pane.table.numberOfSelectedRows, 19_000)
    }

    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for isDark in [true, false] {
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let look = NSAppearance(named: isDark ? .darkAqua : .aqua)
            NSApp?.appearance = look
            let s = try await stage(size: isDark ? nil : ProcessLabRegionsView.smallestSize(scale: ThemeRuntime.scale))
            s.window.appearance = look
            func take(_ name: String) async throws {
                await draw(s)
                let page = try XCTUnwrap(s.window.contentView)
                for view in Self.views(NSView.self, in: page) { view.clipsToBounds = true }
                let picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
                page.cacheDisplay(in: page.bounds, to: picture)
                let png = try XCTUnwrap(picture.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(isDark ? "dark" : "light-small").png"))
            }
            try pane(s).table.selectRowIndexes([1], byExtendingSelection: false)
            try await take("1-regions")
            s.model.filter = "game"
            s.model.address = "0xZZ"
            try await take("2-filtered")
            await s.rig.say(.over(MemoryOver(.ended, "The program ended.")))
            try await take("3-ended")
            s.held.close()
        }
    }
}
