import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3050: first scan, next scan, undo, limits and the file of old values (rows 5 and 8 to 19 of the plan).
final class ProcessMemoryScanTests: XCTestCase {
    private static let start: UInt64 = 0x10000
    private static let page = UInt64(FakeTarget.page)
    private static let pieceSlots = FakeTarget.page

    private func bytes<T: BitwiseCopyable>(_ value: T) -> [UInt8] { withUnsafeBytes(of: value, Array.init) }

    private func values(_ session: ScanSession) throws -> [Int32] {
        try session.result?.places(from: 0, limit: .max).map { place in
            place.bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        } ?? []
    }

    // MARK: Borders and regions

    func testAValueOverTheBorderOfTwoPiecesIsFoundOnce() throws {
        let border = Self.start + 4 * Self.page
        for place in [border - 4, border - 3, border - 1, border] {
            let target = FakeTarget(pages: 8)
            target.put(Int32(0x01020304), at: place)
            let session = ScanSession(memory: target, settings: scanSettings(tempDir()))
            XCTAssertEqual(try first(session, scanRule(.exact, "0x01020304"), step: 1), .done)
            XCTAssertEqual(try addresses(session), [place])
            target.put(Int32(0x01020305), at: place)
            XCTAssertEqual(try next(session, scanRule(.up)), .done)
            XCTAssertEqual(try addresses(session), [place])
            XCTAssertEqual(try session.result?.places(from: 0, limit: 1).last?.bytes, [5, 3, 2, 1])
        }
    }

    func testOnlyRegionsThatTouchAreJoined() throws {
        let page = FakeTarget.page
        func found(gap: UInt64) throws -> [UInt64] {
            let low = [UInt8](repeating: 0, count: page - 2) + [4, 3], high = [2, 1] + [UInt8](repeating: 0, count: page - 2)
            // Handed over from high to low.
            let target = FakeTarget([(Self.start + Self.page + gap, high), (Self.start, low)])
            let session = ScanSession(memory: target, settings: scanSettings(tempDir()))
            XCTAssertEqual(try first(session, scanRule(.exact, "0x01020304"), step: 1), .done)
            return try addresses(session)
        }
        XCTAssertEqual(try found(gap: 0), [Self.start + Self.page - 2])
        XCTAssertEqual(try found(gap: Self.page), [])
        let all = [MemoryRegion(start: 50, size: 0), MemoryRegion(start: .max - 5, size: 100), MemoryRegion(start: 10, size: 10),
                   MemoryRegion(start: 12, size: 2), MemoryRegion(start: 20, size: 5), MemoryRegion(start: 26, size: 1)]
        XCTAssertEqual(AddressRange.joined(all), [AddressRange(start: 10, end: 25), AddressRange(start: 26, end: 27),
                                                  AddressRange(start: .max - 5, end: .max)])
    }

    // MARK: Pages that cannot be read (rows 8 and 9)

    func testABadPageIsCountedAndItsNeighboursAreFound() throws {
        for isShort in [false, true] {
            let target = FakeTarget(pages: 8)
            target.isShort = isShort
            let places = [Self.start + Self.page - 4, Self.start + Self.page, Self.start + 2 * Self.page - 4, Self.start + 2 * Self.page]
            for place in places { target.put(Int32(9), at: place) }
            target.spoil(page: Self.start + Self.page)
            let session = ScanSession(memory: target, settings: scanSettings(tempDir()))
            XCTAssertEqual(try first(session, scanRule(.exact, "9")), .done)
            XCTAssertEqual(try addresses(session), [places[0], places[3]], "short: \(isShort)")
            XCTAssertEqual(session.result?.notReadBytes, Self.page)
            // "Unknown" holds all but the page, and a value that reaches into the page is not held.
            XCTAssertEqual(try first(session, scanRule(.unknown), step: 1), .done)
            XCTAssertEqual(session.result?.count, 7 * FakeTarget.page - 3 - 3)
            XCTAssertEqual(session.result?.notReadBytes, Self.page)
        }
    }

    /// 1 hit per page or every slot a hit: the sparse and the dense way.
    func testPagesGoneBeforeTheNextScanDropOutAndAreCounted() throws {
        for isDense in [false, true] {
            let slots = isDense ? FakeTarget.page / 4 : 1
            func memory(pages: Int) -> [UInt8] {
                let page = (0..<FakeTarget.page / 4).flatMap { bytes(Int32($0 < slots ? 5 : 0)) }
                return Array(repeatElement(page, count: pages).joined())
            }
            let target = FakeTarget([(Self.start, memory(pages: 8)), (0x1000000, memory(pages: 2))])
            let session = ScanSession(memory: target, settings: scanSettings(tempDir()))
            XCTAssertEqual(try first(session, scanRule(.exact, "5")), .done)
            XCTAssertEqual(session.result?.count, 10 * slots)
            // One page is protected, the first region ends two pages earlier, the second is gone, and a new one is there.
            target.spoil(page: Self.start + Self.page)
            target.replace([(Self.start, memory(pages: 6)), (0x2000000, memory(pages: 2))])
            XCTAssertEqual(try next(session, scanRule(.exact, "5")), .done)
            let left = try addresses(session)
            XCTAssertEqual(Set(left.map { ($0 - Self.start) / Self.page }), [0, 2, 3, 4, 5], "dense: \(isDense)")
            XCTAssertEqual(session.result?.count, 5 * slots)
            XCTAssertEqual(session.result?.droppedCount, 5 * slots)
            XCTAssertEqual(session.result?.notReadBytes, 5 * Self.page)
            // Unread pages are zeros in the buffer: they must not look like a change either.
            XCTAssertTrue(session.undo())
            XCTAssertEqual(try next(session, scanRule(.changed)), .done)
            XCTAssertEqual(try addresses(session), [])
            XCTAssertEqual(session.result?.droppedCount, 5 * slots)
        }
    }

    // MARK: Chains, undo (rows 10, 13, 14)

    func testEachScanComparesWithTheOneBefore() throws {
        let target = FakeTarget(pages: 6), a = Self.start + 8, b = Self.start + 5 * Self.page
        let session = ScanSession(memory: target, settings: scanSettings(tempDir()))
        XCTAssertEqual(try first(session, scanRule(.unknown)), .done)
        XCTAssertEqual(session.result?.count, 6 * FakeTarget.page / 4)
        target.put(Int32(10), at: a)
        target.put(Int32(10), at: b)
        XCTAssertEqual(try next(session, scanRule(.up)), .done, "up from a page of zeros")
        XCTAssertEqual(try addresses(session), [a, b])
        // Below 10, above 0: down since the last scan, up since the first.
        target.put(Int32(5), at: a)
        target.put(Int32(12), at: b)
        XCTAssertEqual(try next(session, scanRule(.down)), .done)
        XCTAssertEqual(try addresses(session), [a])
        XCTAssertEqual(try next(session, scanRule(.same)), .done)
        XCTAssertEqual(try addresses(session), [a])
        XCTAssertEqual(try next(session, scanRule(.changed)), .done)
        XCTAssertEqual(try addresses(session), [])
        XCTAssertEqual(session.result?.kind, .changed)
    }

    func testUndoGoesOneStepBackWithTheOldValues() throws {
        let target = FakeTarget(pages: 4), a = Self.start + 8, b = Self.start + 16
        let settings = scanSettings(tempDir())
        let session = ScanSession(memory: target, settings: settings)
        XCTAssertFalse(session.undo())
        target.put(Int32(1), at: a)
        XCTAssertEqual(try first(session, scanRule(.unknown)), .done)
        XCTAssertFalse(session.undo(), "a first scan has no step back")
        XCTAssertEqual(settings.files.live, 1)
        target.put(Int32(2), at: a)
        XCTAssertEqual(try next(session, scanRule(.changed)), .done)
        XCTAssertEqual(try addresses(session), [a])
        XCTAssertEqual(session.undoResult?.kind, .unknown)

        XCTAssertTrue(session.undo())
        XCTAssertFalse(session.undo(), "one step")
        XCTAssertEqual(session.result?.kind, .unknown)
        XCTAssertEqual(session.result?.count, FakeTarget.page)
        // The same number of hits at another place, against the values of the first scan: a is back at 1.
        target.put(Int32(1), at: a)
        target.put(Int32(3), at: b)
        XCTAssertEqual(try next(session, scanRule(.changed)), .done)
        XCTAssertEqual(try addresses(session), [b])
        XCTAssertEqual(try values(session), [3])

        XCTAssertEqual(try next(session, scanRule(.exact, "3")), .done)
        XCTAssertEqual(settings.files.live, 1, "that of the first scan stays: a next one can compare with it")
        XCTAssertEqual(try first(session, scanRule(.unknown)), .done)
        XCTAssertFalse(session.undo(), "a new first scan frees the search before")
        XCTAssertEqual(settings.files.live, 1)
    }

    // MARK: Forms and places (rows 11, 18)

    func testSparseAndDenseGiveTheSameAtTheChange() throws {
        let change = Self.pieceSlots / 64
        for (count, isSparse) in [(change - 1, true), (change, false), (change + 1, false)] {
            let target = FakeTarget(pages: 4)
            let expected = (0..<count).map { Self.start + UInt64($0 * 7 * 4) }
            for (index, place) in expected.enumerated() { target.put(Int32(index + 1), at: place) }
            let session = ScanSession(memory: target, settings: scanSettings(tempDir()))
            XCTAssertEqual(try first(session, scanRule(.more, "0")), .done)
            let form = try XCTUnwrap(session.result?.blocks.last?.form)
            if case .sparse = form { XCTAssertTrue(isSparse, "\(count)") } else { XCTAssertFalse(isSparse, "\(count)") }
            XCTAssertEqual(try addresses(session), expected)
            XCTAssertEqual(try values(session), (0..<count).map { Int32($0 + 1) })
            for place in expected.prefix(3) { target.put(Int32(-1), at: place) }
            XCTAssertEqual(try next(session, scanRule(.down)), .done)
            XCTAssertEqual(try addresses(session), Array(expected.prefix(3)))
        }
    }

    func testPlacesComeInOrderFromAnyNumber() throws {
        let target = FakeTarget(pages: 12)
        // A sparse, a dense and another sparse piece, read by several workers.
        let offsets = [0, 400] + (0..<2000).map { 4 * FakeTarget.page + $0 * 8 } + [9 * FakeTarget.page]
        for offset in offsets { target.put(Int32(offset + 1), at: Self.start + UInt64(offset)) }
        let session = ScanSession(memory: target, settings: scanSettings(tempDir(), workers: 3))
        XCTAssertEqual(try first(session, scanRule(.more, "0")), .done)
        let result = try XCTUnwrap(session.result)
        let all = offsets.map { ScanPlace(address: Self.start + UInt64($0), bytes: bytes(Int32($0 + 1))) }
        XCTAssertEqual(result.count, all.count)
        for (from, limit) in [(0, 5), (1, 1), (2, 1), (65, 3), (66, 200), (1999, 9), (2002, 10), (0, .max)] as [(Int, Int)] {
            XCTAssertEqual(try result.places(from: from, limit: limit), Array(all.dropFirst(from).prefix(limit)), "\(from) \(limit)")
        }
        for (from, limit) in [(2003, 5), (Int.max, .max), (-1, 5), (0, 0)] as [(Int, Int)] {
            XCTAssertEqual(try result.places(from: from, limit: limit), [])
        }
        XCTAssertEqual(try next(session, scanRule(.changed)), .done)
        XCTAssertEqual(try session.result?.places(from: 0, limit: 10), [])
        XCTAssertEqual(try next(session, scanRule(.same)), .done, "a scan over nothing")
        XCTAssertEqual(try first(ScanSession(memory: FakeTarget([]), settings: scanSettings(tempDir())), scanRule(.unknown)), .done)
    }

    // MARK: The file (row 17)

    func testTheFileHasNoNameAndIsForThePersonOnly() throws {
        let folder = tempDir().appendingPathComponent("own/values"), live = LiveCount()
        var file: OldValueFile? = try OldValueFile(folder: folder, live: live)
        let descriptor = try XCTUnwrap(file?.descriptor)
        var info = stat()
        XCTAssertEqual(fstat(descriptor, &info), 0)
        XCTAssertEqual(info.st_mode & 0o7777, 0o600)
        XCTAssertEqual(info.st_nlink, 0)
        XCTAssertEqual(fcntl(descriptor, F_GETFD) & FD_CLOEXEC, FD_CLOEXEC)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertGreaterThan(OldValueFile.freeSpace(of: folder.appendingPathComponent("not/yet")), 0)
        file = nil
        // The number may already be another file's.
        var after = stat()
        XCTAssertTrue(fstat(descriptor, &after) != 0 || after.st_ino != info.st_ino, "closed")
        XCTAssertEqual(live.live, 0)
    }

    func testPagesOfZerosTakeNoRoom() throws {
        let target = FakeTarget(pages: 8), folder = tempDir()
        let session = ScanSession(memory: target, settings: scanSettings(folder))
        XCTAssertEqual(try first(session, scanRule(.unknown)), .done)
        XCTAssertEqual(session.result?.diskBytes, 0)
        // The last byte of a page, and two pages that do not touch.
        target.put(UInt8(1), at: Self.start + 2 * Self.page - 1)
        target.put(UInt8(2), at: Self.start + 3 * Self.page)
        XCTAssertEqual(try first(session, scanRule(.unknown)), .done)
        XCTAssertEqual(session.result?.diskBytes, 2 * Self.page)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        let slot = FakeTarget.page / 4
        XCTAssertEqual(try session.result?.places(from: 2 * slot - 1, limit: 2).map(\.bytes), [[0, 0, 0, 1], [0, 0, 0, 0]])
        XCTAssertEqual(try session.result?.places(from: 3 * slot, limit: 1).map(\.bytes), [[2, 0, 0, 0]])
        XCTAssertEqual(try next(session, scanRule(.changed)), .done)
        XCTAssertEqual(session.result?.count, 0)
    }

    // MARK: Limits (row 16) and the bound of the buffers

    func testEachLimitEndsTheScanWithItsNameAndKeepsTheResult() throws {
        // Two pieces with 100 hits each, sparse: 128 + 100 * 8 bytes of memory per piece.
        let target = FakeTarget(pages: 8)
        for piece in 0..<2 {
            for index in 0..<100 { target.put(Int32(1), at: Self.start + UInt64(piece * 4 * FakeTarget.page + index * 4)) }
        }
        func ends(_ kind: RuleKind, _ text: String = "", free: UInt64 = 1 << 50,
                  _ set: (inout ScanLimits) -> Void) throws -> ScanEnd? {
            var settings = scanSettings(tempDir())
            settings.limits.mustStayFree = 1000
            set(&settings.limits)
            settings.freeSpace = { free }
            let session = ScanSession(memory: target, settings: settings)
            let end = try first(session, scanRule(kind, text))
            XCTAssertEqual(session.result == nil, end != .done)
            XCTAssertEqual(settings.files.live, end == .done && kind == .unknown ? 1 : 0)
            return end
        }
        XCTAssertEqual(try ends(.exact, "1") { $0.results = 200 }, .done)
        XCTAssertEqual(try ends(.exact, "1") { $0.results = 199 }, .stopped(.results(limit: 199)))
        XCTAssertEqual(try ends(.unknown) { $0.results = 1 }, .done, "unknown lists nothing")
        XCTAssertEqual(try ends(.exact, "1") { $0.memory = 2 * 928 }, .done)
        XCTAssertEqual(try ends(.exact, "1") { $0.memory = 2 * 928 - 1 }, .stopped(.memory(limit: 2 * 928 - 1)))
        let all = 8 * Self.page
        XCTAssertEqual(try ends(.unknown) { $0.disk = all }, .done)
        XCTAssertEqual(try ends(.unknown) { $0.disk = all - 1 }, .stopped(.disk(limit: all - 1)))
        XCTAssertEqual(try ends(.unknown, free: all + 1000) { _ in }, .done)
        XCTAssertEqual(try ends(.unknown, free: all + 999) { _ in }, .stopped(.freeSpace(mustStay: 1000)))
        XCTAssertEqual(try ends(.unknown) { $0.mustStayFree = .max }, .stopped(.freeSpace(mustStay: .max)))
    }

    /// Two results count together, and the limit is met in the middle of the scan.
    func testLimitsOfANextScanKeepTheResultBefore() throws {
        let sevens = [Int32](repeating: 7, count: 8 * FakeTarget.page / 4).withUnsafeBytes(Array.init)
        let target = FakeTarget([(Self.start, sevens)])
        var settings = scanSettings(tempDir())
        settings.limits.mustStayFree = 1000
        let free = Shared<UInt64>(1 << 50)
        settings.freeSpace = { free.value }
        settings.limits.disk = 16 * Self.page - 1
        let session = ScanSession(memory: target, settings: settings)
        XCTAssertEqual(try first(session, scanRule(.exact, "7")), .done)
        let held = session.result, reads = target.reads
        XCTAssertEqual(held?.diskBytes, 8 * Self.page)
        XCTAssertEqual(try next(session, scanRule(.same)), .stopped(.disk(limit: 16 * Self.page - 1)))
        XCTAssertEqual(target.reads - reads, 2, "the first piece did fit")
        XCTAssertTrue(session.result === held)
        free.value = 1000
        XCTAssertEqual(try next(session, scanRule(.same)), .stopped(.freeSpace(mustStay: 1000)))
        XCTAssertTrue(session.result === held)
        XCTAssertEqual(settings.files.live, 1)
        XCTAssertEqual(try next(session, scanRule(.changed)), .done, "a scan that writes nothing needs no room")
    }

    func testTheNumberOfBuffersDoesNotGrowWithTheTarget() throws {
        for pages in [16, 160] {
            let settings = scanSettings(tempDir(), workers: 3)
            let sevens = [Int32](repeating: 7, count: pages * FakeTarget.page / 4).withUnsafeBytes(Array.init)
            let session = ScanSession(memory: FakeTarget([(Self.start, sevens)]), settings: settings)
            XCTAssertEqual(try first(session, scanRule(.unknown)), .done)
            XCTAssertLessThanOrEqual(settings.buffers.peak, 3, "a first scan needs one per worker")
            XCTAssertEqual(try next(session, scanRule(.same)), .done)
            XCTAssertEqual(session.result?.count, pages * FakeTarget.page / 4)
            XCTAssertTrue((2...6).contains(settings.buffers.peak), "\(settings.buffers.peak) buffers for \(pages) pages")
            XCTAssertEqual(settings.buffers.live, 0)
        }
    }

    func testRemoveAndKeepOfHits() throws {
        let zeros = [UInt8](repeating: 0, count: 130)
        for range in [0..<0, 0..<1, 0..<64, 63..<65, 5..<129, 129..<130, 0..<130, 64..<500] {
            var hits = PieceHits()
            try zeros.withUnsafeBytes { try PieceCompare.run(scanRule(.unknown, type: .int8), piece: $0, into: &hits) }
            let all = hits, taken = range.clamped(to: 0..<130)
            XCTAssertEqual(hits.remove(range), taken.count)
            let left = (0..<130).filter { !taken.contains($0) }
            XCTAssertEqual(hits.offsets(), left, "\(range)")
            XCTAssertEqual(hits.count, left.count)
            XCTAssertEqual(hits.remove(range), 0)
            var kept = all
            kept.keep(in: hits)
            XCTAssertEqual(kept.offsets(), left)
            var other = all
            other.remove(0..<10)
            other.keep(in: hits)
            XCTAssertEqual(other.offsets(), left.filter { $0 >= 10 })
            XCTAssertEqual(other.count, left.filter { $0 >= 10 }.count)
        }
    }

    // MARK: 64 MB against a simple model (row 19)

    func testSixtyFourMegabytesAgainstASlowModel() throws {
        let slots = 16 << 20, pieceSlots = 1 << 20
        var seed: UInt64 = 3050
        func random() -> UInt64 {
            seed ^= seed << 13
            seed ^= seed >> 7
            seed ^= seed << 17
            return seed
        }
        let memory = UnsafeMutableBufferPointer<Int32>.allocate(capacity: slots)
        defer { memory.deallocate() }
        // The last piece stays zeros.
        memory.initialize(repeating: 0)
        for slot in 0..<slots - pieceSlots { memory[slot] = Int32(truncatingIfNeeded: random() >> 20) }
        let target = RawTarget(UnsafeRawBufferPointer(memory))

        var settings = scanSettings(tempDir(), workers: 4)
        settings.pieceSize = 4 << 20
        let session = ScanSession(memory: target, settings: settings)
        XCTAssertEqual(try first(session, scanRule(.unknown)), .done)
        XCTAssertEqual(session.result?.count, slots)
        XCTAssertEqual(session.result?.diskBytes, 60 << 20)

        // The model: a list of slots and the whole memory at the last scan.
        var held: [Int]?
        var before = [Int32](memory)
        func check(_ expected: [Int], _ name: String) throws {
            let places = try XCTUnwrap(session.result).places(from: 0, limit: .max)
            XCTAssertEqual(places.count, expected.count, name)
            let wrong = zip(places, expected).first { (place, slot) -> Bool in
                place.address != RawTarget.start + UInt64(slot * 4)
                    || place.bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) } != before[slot]
            }
            XCTAssertTrue(wrong == nil, "\(name): \(String(describing: wrong))")
        }
        let rounds: [(RuleKind, (Int32, Int32) -> Bool)] = [
            (.changed, { $0 != $1 }), (.up, { $0 > $1 }), (.same, { $0 == $1 }), (.down, { $0 < $1 }), (.changed, { $0 != $1 }),
        ]
        for (number, (kind, fits)) in rounds.enumerated() {
            // Many changes in the first and the last piece, few in the others.
            for _ in 0..<60_000 { memory[Int(random() % UInt64(pieceSlots))] &+= Int32(random() % 9) - 4 }
            for _ in 0..<60_000 { memory[slots - 1 - Int(random() % UInt64(pieceSlots))] &+= Int32(random() % 9) - 4 }
            for _ in 0..<5_000 { memory[Int(random() % UInt64(slots))] &+= Int32(random() % 9) - 4 }
            let name = "round \(number) \(kind)", older = held, oldValues = before, base = session.result
            var fit: [Int] = []
            if let held {
                for slot in held where fits(memory[slot], before[slot]) { fit.append(slot) }
            } else {
                for slot in 0..<slots where fits(memory[slot], before[slot]) { fit.append(slot) }
            }
            XCTAssertEqual(try next(session, scanRule(kind)), .done)
            before = [Int32](memory)
            try check(fit, name)

            XCTAssertTrue(session.undo())
            XCTAssertTrue(session.result === base)
            if let older {
                before = oldValues
                try check(older, "\(name), undone")
                before = [Int32](memory)
            }
            XCTAssertEqual(try next(session, scanRule(kind)), .done)
            try check(fit, "\(name), again")
            held = fit
        }
        XCTAssertFalse(held?.isEmpty ?? true, "the last round still holds something")
        XCTAssertEqual([settings.buffers.live, settings.files.live <= 2 ? 0 : 1], [0, 0])
    }
}

/// Memory of the test itself, read without a lock: it changes between scans only.
private final class RawTarget: TargetMemory, @unchecked Sendable {
    static let start: UInt64 = 0x1_0000_0000
    let pageSize = 16_384
    private let bytes: UnsafeRawBufferPointer
    init(_ bytes: UnsafeRawBufferPointer) { self.bytes = bytes }

    func regions() throws(ReadFault) -> [MemoryRegion] { [MemoryRegion(start: Self.start, size: UInt64(bytes.count))] }

    func read(_ address: UInt64, into buffer: UnsafeMutableRawBufferPointer) throws(ReadFault) -> Int {
        let offset = Int(address - Self.start)
        buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[offset..<offset + buffer.count]))
        return buffer.count
    }
}
