import Darwin
import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3570: a search that looks only at pages the program has changed: the kernel's answers made up, and the sample host.
final class ProcessMemoryChangedPagesTests: XCTestCase {
    private static let page: UInt64 = 0x4000, beside = ChangedPages.beside
    private static let changed: Int32 = 0xD, untouched: Int32 = 0x85

    // MARK: made-up answers

    /// The words as the trial saw them, and those it could not bring about.
    func testWhichAnswersLeaveAPageOut() {
        let rows: [(Int32, Bool, String)] = [
            (0, false, "never used, or of a file and not in memory"), (0x85, false, "of a file, as it came"), (0x81, false, "the same, not read lately"),
            (0x185, false, "of a library of the system"), (0x89, true, "of a file, waits to be written back"), (0x5, true, "only read: cannot be told"),
            (0xD, true, "written"), (0x9, true, "written, not read lately"), (0x2D, true, "a copy of its own"), (0x10, true, "paged out"), (0x30, true, "a copy, paged out"),
            (0x90, true, "paged out"), (0x95, true, "both"), (0xA5, true, "a copy and of a file: cannot be told"), (0x801, true, "may be used again"), (0x80, true, "no sense"), (-1, true, "all at once"),
        ]
        for (says, isChanged, what) in rows { XCTAssertEqual(ChangedPages.isChanged(says), isChanged, what) }
    }

    private func region(_ start: UInt64, _ pages: UInt64) -> MachRegion {
        MachRegion(memory: MemoryRegion(start: start, size: pages * Self.page), protection: 3, tag: 1)
    }
    /// Asks as the walk does; `changed`: the numbers of the pages, from address 0 on.
    private func found(_ regions: [MachRegion], _ changed: Set<UInt64>) -> [Range<UInt64>] {
        var pages = ChangedPages(pageSize: Int(Self.page)) { address, count in
            (0..<count).map { changed.contains(address / Self.page + UInt64($0)) ? Self.changed : 0 }
        }
        for region in regions { pages.take(region, canTell: true) }
        return pages.found.map { $0.memory.start..<$0.memory.start + $0.memory.size }
    }

    func testRunsOfChangedPagesWithALittleBesideThem() {
        let p = Self.page, b = Self.beside
        XCTAssertEqual(found([region(p, 6)], []), [])
        XCTAssertEqual(found([region(p, 6)], [2, 3, 6]), [2 * p - b..<4 * p + b, 6 * p - b..<7 * p], "never beyond the region")
        XCTAssertEqual(found([region(p, 2)], [1, 2]), [p..<3 * p])
        XCTAssertEqual(found([region(p, 3)], [1, 3]), [p..<2 * p + b, 3 * p - b..<4 * p], "one page between them stays out")
        // Two regions that touch: a value can lie over that border too.
        XCTAssertEqual(found([region(p, 2), region(3 * p, 2)], [2]), [2 * p - b..<3 * p, 3 * p..<3 * p + b])
        XCTAssertEqual(found([region(p, 2), region(3 * p, 2)], [3]), [3 * p - b..<3 * p, 3 * p..<4 * p + b])
        XCTAssertEqual(found([region(p, 2), region(4 * p, 2)], [2, 5]), [2 * p - b..<3 * p, 5 * p - b..<6 * p], "these do not touch")
        // Over the border of two questions.
        let most = UInt64(ChangedPages.most)
        XCTAssertEqual(found([region(0, 2 * most + 1)], [most - 1, most, 2 * most]), [(most - 1) * p - b..<(most + 1) * p + b, 2 * most * p - b..<(2 * most + 1) * p])
    }

    /// #3580: what a walk with this limit finds, and how many pages it asks for in each question.
    private func limited(_ limit: Int, _ regions: [MachRegion], _ changed: Set<UInt64>) -> (found: [Range<UInt64>], asked: [Int]) {
        var asked: [Int] = []
        var pages = ChangedPages(pageSize: Int(Self.page), limit: limit) { address, count in
            asked.append(count)
            return (0..<count).map { changed.contains(address / Self.page + UInt64($0)) ? Self.changed : 0 }
        }
        for region in regions { pages.take(region, canTell: true) }
        return (pages.found.map { $0.memory.start..<$0.memory.start + $0.memory.size }, asked)
    }

    func testBehindTheLimitAllCountsAsChanged() {
        let p = Self.page, b = Self.beside
        // Pages 1 to 4, then 5 to 8, which touch them, then 20 to 23, which do not.
        let regions = [region(p, 4), region(5 * p, 4), region(20 * p, 4)], changed: Set<UInt64> = [2, 6, 21]
        let usual = found(regions, changed)
        XCTAssertEqual(usual, [2 * p - b..<3 * p + b, 6 * p - b..<7 * p + b, 21 * p - b..<22 * p + b])
        for limit in [13, 12] {
            let walk = limited(limit, regions, changed)
            XCTAssertEqual(walk.found, usual, "\(limit): not reached, or exactly at the end")
            XCTAssertEqual(walk.asked, [4, 4, 4], "\(limit)")
        }
        // In the middle of the second region: its rest is one run, and the region after it is whole.
        var walk = limited(6, regions, changed)
        XCTAssertEqual(walk.found, [2 * p - b..<3 * p + b, 6 * p - b..<9 * p, 20 * p..<24 * p], "the rest joins the changed page before it")
        XCTAssertEqual(walk.asked, [4, 2])
        walk = limited(7, regions, changed)
        XCTAssertEqual(walk.found, [2 * p - b..<3 * p + b, 6 * p - b..<7 * p + b, 8 * p - b..<9 * p, 20 * p..<24 * p], "an untouched page before the rest stays out")
        XCTAssertEqual(walk.asked, [4, 3])
        // In the middle of the first: the one that touches it is whole, with nothing beside it twice.
        walk = limited(3, regions, changed)
        XCTAssertEqual(walk.found, [2 * p - b..<3 * p + b, 4 * p - b..<5 * p, 5 * p..<9 * p, 20 * p..<24 * p])
        XCTAssertEqual(walk.asked, [3])
        // Exactly between two that touch: a value can lie over that border.
        walk = limited(4, regions, changed)
        XCTAssertEqual(walk.found, [2 * p - b..<3 * p + b, 5 * p - b..<5 * p, 5 * p..<9 * p, 20 * p..<24 * p])
        XCTAssertEqual(walk.asked, [4])
        for none in [0, -1] {
            walk = limited(none, regions, changed)
            XCTAssertEqual(walk.found, [p..<5 * p, 5 * p..<9 * p, 20 * p..<24 * p])
            XCTAssertEqual(walk.asked, [])
        }
        // The highest region of whole pages that the walk can give: no overflow.
        let top = UInt64.max - 4 * p + 1
        XCTAssertEqual(limited(1, [region(top - p, 4)], []).found, [top - b..<top + 3 * p])
    }

    /// Each walk has the whole limit again.
    func testAMapOfOneTerabyteAsksNoMoreThanTheLimit() throws {
        let p = Self.page, size = UInt64(1) << 40, limit = UInt64(ChangedPages.limit), asked = Shared<[UInt64]>([]), pages = Shared(UInt64(0))
        let reader = try reader([MapEntry(start: p, size: size)], Self.only, asked: asked) { _, count in
            pages.change { $0 += UInt64(count) }
            return Array(repeating: 0, count: count)
        }
        for walk in UInt64(1)...2 {
            let start = p + limit * p - Self.beside
            XCTAssertEqual(try reader.regions(), [MemoryRegion(start: start, size: p + size - start)], "walk \(walk)")
            XCTAssertEqual(pages.value, walk * limit, "walk \(walk)")
            XCTAssertEqual(UInt64(asked.value.count), walk * limit / UInt64(ChangedPages.most), "walk \(walk)")
        }
    }

    /// The reader over a made-up kernel: these entries, and this answer for their pages.
    private func reader(_ entries: [MapEntry], _ filter: RegionFilter, asked: Shared<[UInt64]> = Shared([]), isGone: Shared<Bool> = Shared(false), bytes: [UInt64: UInt8] = [:],
                        pages: @escaping @Sendable (UInt64, Int) -> [Int32]?) throws -> MachReader {
        var calls = MachCalls()
        let one = TargetIdentity(pid: 4711, version: 1)
        calls.identity = { _ in isGone.value ? nil : one }
        calls.pageSize = { _ in Int(Self.page) }
        calls.region = { _, address, _ in
            if isGone.value { return (KERN_INVALID_ADDRESS, MapEntry(start: 0, size: 0)) }
            return entries.first { address < $0.start + $0.size }.map { (KERN_SUCCESS, $0) } ?? (KERN_INVALID_ADDRESS, MapEntry(start: 0, size: 0))
        }
        calls.pages = { _, address, count, _ in
            asked.change { $0.append(address) }
            return pages(address, count)
        }
        calls.read = { _, address, buffer in
            for index in buffer.indices { buffer[index] = bytes[address + UInt64(index)] ?? 0 }
            return (KERN_SUCCESS, UInt64(buffer.count))
        }
        return try MachReader(port: 0, expecting: one, filter: filter, calls: calls)
    }
    private static let only = {
        var filter = RegionFilter()
        (filter.changedOnly, filter.privateOnly) = (true, false)
        return filter
    }()

    func testWhatCannotBeToldCountsAsChanged() throws {
        let p = Self.page, entry = MapEntry(start: 4 * p, size: 4 * p), whole = [MemoryRegion(start: 4 * p, size: 4 * p)]
        let odd: [(String, @Sendable (UInt64, Int) -> [Int32]?)] = [("an error", { _, _ in nil }), ("nothing", { _, _ in [] }), ("too few", { _, count in Array(repeating: 0, count: count - 1) }), ("too many", { _, count in Array(repeating: 0, count: count + 1) })]
        for (what, pages) in odd { XCTAssertEqual(try reader([entry], Self.only, pages: pages).regions(), whole, what) }
        XCTAssertEqual(try reader([entry], Self.only) { _, count in Array(repeating: 0, count: count) }.map(), MachMap(regions: [], isWhole: true), "gone meanwhile, or never used")
        // A file: shared, its pages look untouched once they are written back. Mapped for itself, they tell.
        for (share, isBacked, wanted) in [(SM_PRIVATE, true, whole), (SM_SHARED, true, whole), (SM_TRUESHARED, true, whole), (SM_COW, true, []), (SM_PRIVATE, false, []), (SM_SHARED, false, [])] {
            let asked = Shared<[UInt64]>([])
            let found = try reader([MapEntry(start: 4 * p, size: 4 * p, share: Int32(share), isBacked: isBacked)], Self.only, asked: asked) { _, count in Array(repeating: Self.untouched, count: count) }.regions()
            XCTAssertEqual(found, wanted, "\(share) \(isBacked)")
            XCTAssertEqual(asked.value.isEmpty, !wanted.isEmpty, "\(share) \(isBacked)")
        }
        // Without the switch nobody asks.
        let asked = Shared<[UInt64]>([])
        XCTAssertEqual(try reader([entry], .usual, asked: asked) { _, _ in nil }.regions(), whole)
        XCTAssertEqual(asked.value, [])
    }

    func testAProgramThatEndsDuringTheQuestionIsGone() throws {
        let isGone = Shared(false)
        let reader = try reader([MapEntry(start: Self.page, size: Self.page)], Self.only, isGone: isGone) { _, _ in
            isGone.value = true
            return nil
        }
        XCTAssertThrowsError(try reader.map()) { XCTAssertEqual($0 as? ReadFault, .targetGone) }
    }

    func testATextOverTheBorderOfAChangedPageIsFound() throws {
        let p = Self.page, text = Array("border".utf8)
        var bytes: [UInt64: UInt8] = [:]
        // Into the changed page, out of it, and one far from it.
        for start in [2 * p - 3, 3 * p - 3, 4 * p - 3] { for (index, byte) in text.enumerated() { bytes[start + UInt64(index)] = byte } }
        let memory = try reader([MapEntry(start: p, size: 5 * p)], Self.only, bytes: bytes) { address, count in (0..<count).map { address / p + UInt64($0) == 2 ? Self.changed : 0 } }
        let session = ScanSession(memory: memory, settings: scanSettings(tempDir())), rule = try ScanRule(.exact, searchText: "border")
        XCTAssertEqual(try ending { try session.first(rule, done: $0) }, .done)
        XCTAssertEqual(try session.result?.places(from: 0, limit: 9).map(\.address), [2 * p - 3, 3 * p - 3])
    }

    // MARK: the sample host

    private func rig() throws -> PracticeRig {
        let rig = try PracticeRig()
        addTeardownBlock { rig.end() }
        return rig
    }
    /// A file of so many pages, written back to the disk, as one that a program brings along.
    private func file(_ name: String, pages: Int) throws -> String {
        let url = tempDir().appendingPathComponent(name)
        try Data((0..<pages * Int(getpagesize())).map { UInt8(truncatingIfNeeded: $0 / 7 + 1) }).write(to: url)
        let file = open(url.path, O_RDWR)
        defer { close(file) }
        XCTAssertEqual(fsync(file), 0)
        return url.path
    }
    private func holds(_ rig: PracticeRig, _ filter: RegionFilter, _ address: UInt64) throws -> Bool {
        try rig.reader(filter).regions().contains { address >= $0.start && address - $0.start < $0.size }
    }

    func testInTheSampleHostEachChangedPageIsInAndUntouchedOnesAreOut() throws {
        let rig = try rig(), page = UInt64(getpagesize())
        XCTAssertEqual(try rig.child.ask("put 0x10 5"), "error not there")
        // Linked a moment ago, its own pages could still wait for the disk, and such a page counts as changed.
        let program = open(Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("MemoryPractice").path, O_RDONLY)
        defer { close(program) }
        XCTAssertEqual(fsync(program), 0)
        for (kind, what) in [("fresh", "8"), ("own", try file("own", pages: 8)), ("program", "0")] {
            let base = try rig.made("lay \(kind) \(what)")
            for number in UInt64(0)..<8 {
                XCTAssertFalse(try holds(rig, Self.only, base + number * page + page / 2), "\(kind): page \(number), untouched")
                XCTAssertTrue(try holds(rig, .usual, base + number * page), "\(kind): page \(number), without the switch")
            }
            let old = try rig.child.ask("get \(PlaceText.hex(base + 2 * page))").split(separator: " ").last ?? ""
            // Written by the program, written and changed back, written by this tool. Then once more after a fork.
            XCTAssertEqual(try rig.child.ask("put \(PlaceText.hex(base + page)) 77"), "ok put 77")
            _ = try rig.child.ask("put \(PlaceText.hex(base + 2 * page)) 78")
            XCTAssertEqual(try rig.child.ask("put \(PlaceText.hex(base + 2 * page)) \(old)"), "ok put \(old)")
            guard case .written = try rig.writer().write([1, 2, 3, 4], at: base + 4 * page) else { return XCTFail("\(kind): not written") }
            for _ in 0..<2 {
                for number in [UInt64(1), 2, 4] { XCTAssertTrue(try holds(rig, Self.only, base + number * page + page / 2), "\(kind): page \(number), changed") }
                for number in [UInt64(6), 7] { XCTAssertFalse(try holds(rig, Self.only, base + number * page + page / 2), "\(kind): page \(number), untouched") }
                XCTAssertTrue(try rig.child.ask("copy").hasPrefix("ok copy"))
            }
        }
        // A shared file says nothing of a page that was written back, so all of it is looked at.
        let base = try rig.made("lay shared \(try file("shared", pages: 4))")
        _ = try rig.child.ask("put \(PlaceText.hex(base + page)) 77")
        XCTAssertEqual(try rig.child.ask("back \(PlaceText.hex(base + page))"), "ok back")
        for number in UInt64(0)..<4 { XCTAssertTrue(try holds(rig, Self.only, base + number * page), "shared: page \(number)") }
    }

    /// What the hint says: a page that changes for the first time after such a search is not found again. Without the switch it is.
    func testAnUnknownSearchFindsLaterChangesOnlyInPagesThatWereChangedBefore() throws {
        for changedOnly in [true, false] {
            let rig = try rig(), page = UInt64(getpagesize()), base = try rig.made("lay fresh 8")
            _ = try rig.child.ask("put \(PlaceText.hex(base + page)) 5")
            var filter = RegionFilter()
            filter.changedOnly = changedOnly
            let session = ScanSession(memory: try rig.reader(filter), settings: scanSettings(tempDir(), workers: 2))
            XCTAssertEqual(try ending { try session.first(try scanRule(.unknown), done: $0) }, .done)
            // In the page of before, at another place of it, and in one never used.
            for place in [base + page, base + page + 64, base + 6 * page] { _ = try rig.child.ask("put \(PlaceText.hex(place)) 9") }
            XCTAssertEqual(try ending { try session.next(try scanRule(.changed), done: $0) }, .done)
            let found = Set(try session.result?.places(from: 0, limit: .max).map(\.address) ?? [])
            XCTAssertTrue(found.isSuperset(of: [base + page, base + page + 64]), "\(changedOnly)")
            XCTAssertEqual(found.contains(base + 6 * page), !changedOnly)
        }
    }

    /// Says how long it takes and how much is kept; no time turns it red. With PROSPER_HEAVY_TESTS=1 it is 1 GB.
    func testTheCostOfAnUnknownSearchWithATenthChanged() throws {
        let isHeavy = ProcessInfo.processInfo.environment["PROSPER_HEAVY_TESTS"] == "1"
        let pages = UInt64(isHeavy ? 1 << 30 : 64 << 20) / UInt64(getpagesize()), rig = try rig(), base = try rig.made("lay fresh \(pages)")
        for number in stride(from: UInt64(0), to: pages, by: 10) { _ = try rig.child.ask("put \(PlaceText.hex(base + number * UInt64(getpagesize()))) 5") }
        var kept: [UInt64] = []
        // With the switch first: a search without it brings every page in.
        for changedOnly in [true, false] {
            var filter = RegionFilter()
            filter.changedOnly = changedOnly
            let reader = try rig.reader(filter), clock = ContinuousClock()
            var size: UInt64 = 0
            let walk = try clock.measure { size = try reader.regions().reduce(0) { $0 + $1.size } }
            let session = ScanSession(memory: reader, settings: ScanSettings(folder: tempDir(), freeSpace: { 1 << 50 }))
            let time = try clock.measure { XCTAssertEqual(try ending { try session.first(try scanRule(.unknown), done: $0) }, .done) }
            print("#3570 \(pages) pages, a tenth changed, \(changedOnly ? "only changed" : "all"): \(size >> 20) MB looked at, \((session.result?.diskBytes ?? 0) >> 20) MB kept on the disk, list \(walk), search \(time)")
            kept.append(size)
        }
        XCTAssertLessThan(try XCTUnwrap(kept.first), try XCTUnwrap(kept.last) / 4)
    }
}
