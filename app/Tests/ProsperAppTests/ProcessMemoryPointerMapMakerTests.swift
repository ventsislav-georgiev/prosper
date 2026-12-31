import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3463: the map made from a running program, on made-up memory.
final class ProcessMemoryPointerMapMakerTests: XCTestCase {
    private typealias Rig = MapMakerRig
    private static let page = MapMakerRig.page

    private func file() -> URL { tempDir().appendingPathComponent("maps/one") }

    // MARK: Which pairs

    func testAMapHoldsWhatASlowWalkFindsAndNothingElse() throws {
        let rows: [(String, Set<String>, UInt64, (inout PointerMapSettings) -> Void)] = [
            ("defaults", Rig.usual, 8, { _ in }),
            ("step 4", Rig.usual, 4, { $0.step = 4 }),
            ("one worker", Rig.usual, 8, { $0.workers = 1 }),
            ("read-only too", Rig.usual.union(["constant"]), 8, { $0.readOnlyToo = true }),
            ("mapped files", Rig.usual.union(["file"]), 8, { $0.mappedFiles = true }),
            ("the system's", Rig.usual.union(["system"]), 8, { $0.systemLibraries = true }),
            ("no signatures", Rig.usual, 8, { $0.hasSignatures = false }),
            ("all", Rig.usual.union(["constant", "file", "system"]), 4,
             { ($0.readOnlyToo, $0.mappedFiles, $0.systemLibraries, $0.step) = (true, true, true, 4) }),
        ]
        for (number, row) in rows.enumerated() {
            let rig = Rig(seed: UInt64(3463 + number)), file = file(), settings = rig.settings(row.3)
            let numbers = try XCTUnwrap(Rig.made(rig.maker(file, settings).run()), row.0)
            let map = try PointerMap(opening: file), slow = rig.slow(row.1, step: row.2, dropsTop: !settings.hasSignatures)
            XCTAssertGreaterThan(slow.count, 500, row.0)
            XCTAssertEqual(map.count, slow.count, row.0)
            XCTAssertTrue(Rig.pairs(map) == slow, row.0)
            XCTAssertNoThrow(try map.check(), row.0)
            let bytes = Rig.parts.filter { row.1.contains($0.name) }.reduce(0) { $0 + UInt64($1.pages) * Self.page }
            XCTAssertEqual([numbers.done, numbers.all, numbers.notRead, numbers.pairs], [bytes, bytes, 0, UInt64(slow.count)], row.0)
        }
    }

    func testEachKindOfValueCountsAsItShould() throws {
        let heap = Rig.heap, data = Rig.program + Self.page
        let there: [(String, UInt64, UInt64, UInt64)] = [
            ("tagged", heap, heap + 0x100 | 0x0A << 56, heap + 0x100),
            ("signed", heap + 8, heap + 0x108 | 0x7FAB << 47, heap + 0x108),
            ("at a region's last 8 bytes", heap + 9 * Self.page - 8, heap + 0x110, heap + 0x110),
            ("to a region's last byte", heap + 16, heap + 9 * Self.page - 1, heap + 9 * Self.page - 1),
            ("over a piece's border", heap + 2 * Self.page - 4, heap + 0x118, heap + 0x118),
            ("over a border of two regions", heap + 7 * Self.page - 4, heap + 0x120, heap + 0x120),
            ("in the program", data, heap, heap),
            ("in locked data", Rig.program + 3 * Self.page, data + 8, data + 8),
        ]
        let missing: [(String, UInt64, UInt64)] = [
            ("into a hole", heap + 24, heap + 15 * Self.page), ("just behind a region", heap + 32, heap + 9 * Self.page),
            ("just before one", heap + 40, heap - 1), ("behind the last", heap + 48, 0x7FFF_0000_0000),
            ("to code", heap + 56, Rig.program + 8), ("off the step", heap + 66, heap),
            ("into memory that is left out", heap + 80, heap + 20 * Self.page),
            ("in memory that is left out", heap + 20 * Self.page, heap), ("in the system's", Rig.apple, heap),
        ]
        let rig = Rig(words: there.map { ($0.1, $0.2) } + missing.map { ($0.1, $0.2) }), file = file()
        _ = try XCTUnwrap(Rig.made(rig.maker(file, rig.settings { $0.step = 4 }).run()))
        let map = try PointerMap(opening: file)
        for (what, place, _, value) in there { XCTAssertTrue(map.value(at: place) == value, what) }
        for (what, place, _) in missing { XCTAssertTrue(map.value(at: place) == nil, what) }
        XCTAssertEqual(map.count, there.count)
    }

    func testTheHighestBitCountsOnlyWhereItCanBeASignature() throws {
        let main = NamesRig.Module(path: "/Users/example/Secret", slide: 0, isMain: true)
        var signed = main
        (signed.maker.cpu, signed.maker.subtype) = (0x0100_000C, 2)
        var plain = main
        (plain.maker.cpu, plain.maker.subtype) = (0x0100_000C, 0)
        for (module, count) in [(signed, 1), (plain, 0)] {
            let names = NamesRig([module]).names()
            XCTAssertEqual(names.look(), .known)
            let has = PointerMapSettings(for: try XCTUnwrap(names.modules)).hasSignatures
            let rig = Rig(words: [(Rig.heap, Rig.heap + 8 | 1 << 63)]), file = file()
            _ = try XCTUnwrap(Rig.made(rig.maker(file, rig.settings { $0.hasSignatures = has }).run()))
            XCTAssertEqual(try PointerMap(opening: file).count, count)
        }
    }

    func testTheMaskIsAsWideAsThisMacsAddresses() {
        let highest = UInt64(MACH_VM_MAX_ADDRESS_RAW)
        XCTAssertTrue(highest & ~PointerMapSettings.addressBits == 0, "each address fits")
        XCTAssertTrue(highest > PointerMapSettings.addressBits / 2, "and no bit is left over")
    }

    // MARK: The whole way

    func testTheKnownWayIsFoundInTheMadeMap() throws {
        let heap = Rig.heap, start = Rig.program + Self.page + 0x40
        for steps in 1...6 {
            // Object n lies at heap + n * 0x3000 and holds the next at 0x10 + 8 * n; two of the values have bits above.
            func object(_ number: Int) -> UInt64 { heap + UInt64(number) * 0x3000 }
            func field(_ number: Int) -> UInt64 { 0x10 + 8 * UInt64(number) }
            var words = [(start, object(1) | 0x0A << 56)]
            for number in 1..<max(steps, 1) { words.append((object(number) + field(number), object(number + 1) | (number == 2 ? 0x1234 << 47 : 0))) }
            let goal = object(steps) + field(steps), rig = Rig(words: words), file = file()
            _ = try XCTUnwrap(Rig.made(rig.maker(file, rig.settings()).run()))
            let map = try PointerMap(opening: file)
            var paths: [PointerPath] = []
            let search = try PointerSearch(map, from: PointerSearchBranch(address: goal), settings: SearchRig.settings { $0.depth = 6 })
            XCTAssertEqual(search.run { paths.append($0); return true }.end, .done)
            XCTAssertEqual(paths.count, 1, "\(steps) steps")
            XCTAssertTrue(paths.first?.offsets == (1...steps).map { Int64(field($0)) }, "\(steps) steps")
            XCTAssertTrue(paths.first.flatMap { map.address(of: $0.start) } == start, "\(steps) steps")
        }
    }

    func testTheMapKeepsLibrariesRegionsNamesMaskAndDate() throws {
        let rig = Rig(seed: 1), file = file(), before = Date()
        _ = try XCTUnwrap(Rig.made(rig.maker(file, rig.settings()).run()))
        let map = try PointerMap(opening: file)
        XCTAssertTrue(map.libraries == Rig.libraries)
        XCTAssertTrue(map.names == PointerMapRig.names)
        XCTAssertTrue(map.mask == 0x7FFF_FFFF_FFFF && map.program == PointerMapRig.program)
        XCTAssertTrue(map.made >= before - 1 && map.made <= Date() + 1)
        let heap = Rig.heap, data = Rig.program + Self.page
        XCTAssertTrue(map.regions == [
            .init(start: data, length: 2 * Self.page, tag: .other, access: [.read, .write]),
            .init(start: data + 2 * Self.page, length: Self.page, tag: .other, access: .read),
            .init(start: heap, length: 7 * Self.page, tag: .heap, access: [.read, .write]),
            .init(start: heap + 7 * Self.page, length: 2 * Self.page, tag: .stack, access: [.read, .write]),
        ])
        var info = stat()
        XCTAssertEqual(stat(file.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        XCTAssertEqual(stat(file.deletingLastPathComponent().path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
    }

    func testTheEmptyRoomBeforeAProgramIsNoSegment() throws {
        let names = NamesRig([.init(path: "/usr/lib/libz.dylib", slide: 0x4000_0000, id: 2, isCached: true),
                              .init(path: "/Users/example/Secret", slide: 0x1000_0000, isMain: true)]).names()
        XCTAssertEqual(names.look(), .known)
        let list = try XCTUnwrap(names.modules), libraries = PointerMapLibrary.all(in: list)
        XCTAssertTrue(list.main?.segments.first?.name == "__PAGEZERO", "it was there")
        XCTAssertEqual(libraries.map(\.entry.isProgram), [true, false], "the program first")
        XCTAssertEqual(libraries.map(\.isApple), [false, true])
        XCTAssertEqual(libraries.first?.segments.map(\.name), ["__TEXT", "__DATA", "__LINKEDIT"])
        XCTAssertFalse(libraries.last?.segments.contains { $0.name == "__LINKEDIT" } ?? true, "the shared tables are nobody's")
        for library in libraries {
            XCTAssertTrue(library.uuid != nil)
            XCTAssertTrue(library.segments.allSatisfy { $0.start >= library.entry.start }, "none begins before its library")
        }
    }

    // MARK: Memory that goes away

    func testAPageLostMidwayIsLeftOutAndCounted() throws {
        for (count, hasGaps) in [(1, false), (2, true)] {
            for isShort in [false, true] {
                let rig = Rig(seed: 9), file = file(), lost = (0..<UInt64(count)).map { Rig.heap + (2 + $0) * Self.page }
                rig.target.isShort = isShort
                rig.target.onRead = { [target = rig.target] number in if number == 1 { for page in lost { target.spoil(page: page) } } }
                let numbers = try XCTUnwrap(Rig.made(rig.maker(file, rig.settings { ($0.step, $0.workers) = (4, 1) }).run()))
                XCTAssertEqual(numbers.notRead, UInt64(count) * Self.page)
                XCTAssertEqual(numbers.done, numbers.all, "looked at, all the same")
                XCTAssertEqual(numbers.hasGaps, hasGaps, "\(count) of 12 pages")
                XCTAssertTrue(Rig.pairs(try PointerMap(opening: file)) == rig.slow(Rig.usual, step: 4, lost: Set(lost)))
            }
        }
    }

    func testTheProgramsEndMidwayGivesNoMap() throws {
        let rig = Rig(seed: 2), file = file()
        rig.target.onRead = { [target = rig.target] number in if number == 3 { target.end() } }
        XCTAssertEqual(rig.maker(file, rig.settings()).run(), .stopped(.targetGone))
        XCTAssertEqual(try PointerMapRig.inFolder(file), [])
    }

    // MARK: Ending it

    func testCancelEndsWithinAPieceAndLeavesNoFile() throws {
        let rig = Rig(seed: 3), file = file(), settings = rig.settings { $0.workers = 1 }, maker = rig.maker(file, settings)
        rig.target.onRead = { if $0 == 2 { maker.cancel() } }
        XCTAssertEqual(maker.run(), .stopped(.cancelled))
        XCTAssertEqual(rig.target.reads, 2, "nothing is read after it")
        XCTAssertEqual(settings.buffers.live, 0)
        XCTAssertEqual(try PointerMapRig.inFolder(file), [])
        XCTAssertEqual(maker.run(), .stopped(.file(.closed)), "a maker works once")
        XCTAssertEqual(rig.target.reads, 2)
        rig.target.onRead = { _ in }

        let early = rig.maker(file, rig.settings())
        early.cancel()
        XCTAssertEqual(early.run(), .stopped(.cancelled))
        XCTAssertEqual(rig.target.reads, 2, "it never began")
    }

    func testCancelWhileTheFileIsWrittenLeavesTheOldMap() throws {
        let rig = Rig(seed: 4), file = file(), held = Shared<PointerMapMaker?>(nil), wasWriting = Shared(false)
        _ = try XCTUnwrap(Rig.made(rig.maker(file, rig.settings()).run()))
        let old = try Data(contentsOf: file)
        // The file reaches the disk as a whole just before it is checked and named.
        let maker = rig.maker(file, rig.settings {
            $0.calls.sync = { _ in
                wasWriting.value = held.value?.progress.isWriting ?? false
                held.value?.cancel()
                return true
            }
        })
        held.value = maker
        XCTAssertEqual(maker.run(), .stopped(.cancelled))
        held.value = nil
        XCTAssertTrue(wasWriting.value)
        XCTAssertEqual(try PointerMapRig.inFolder(file), ["one"])
        XCTAssertTrue(try Data(contentsOf: file) == old)
    }

    func testCancelAfterTheMapHasItsNameChangesNothing() throws {
        let rig = Rig(seed: 4), file = file(), maker = rig.maker(file, rig.settings())
        _ = try XCTUnwrap(Rig.made(maker.run()))
        maker.cancel()
        XCTAssertNoThrow(try PointerMap(opening: file).check())
    }

    // MARK: Limits

    func testEachLimitIsToldAndLeavesNoMap() throws {
        let rig = Rig(seed: 5), pairs = UInt64(rig.slow(Rig.usual).count), size = PointerMap.size(ofPairs: pairs)
        let file = file(), most: UInt64 = size / 2
        XCTAssertEqual(rig.maker(file, rig.settings { $0.limits.file = most }).run(), .stopped(.size(limit: most)))
        XCTAssertEqual(try PointerMapRig.inFolder(file), [])

        // The file, and what the writer holds in memory at most.
        let stays: UInt64 = 10_000_000_000, needed = stays + size + min(size, (1 << 16) / 3 * 4)
        XCTAssertEqual(PointerMapSettings().mustStayFree, stays)
        XCTAssertEqual(rig.maker(file, rig.settings { $0.freeSpace = { needed - 1 } }).run(), .stopped(.freeSpace(mustStay: stays)))
        XCTAssertEqual(try PointerMapRig.inFolder(file), [])
        _ = try XCTUnwrap(Rig.made(rig.maker(file, rig.settings { $0.freeSpace = { needed } }).run()))

        let reads = rig.target.reads
        XCTAssertEqual(rig.maker(file, rig.settings { $0.freeSpace = { 0 } }).run(), .stopped(.freeSpace(mustStay: stays)))
        XCTAssertEqual(rig.maker(file, rig.settings { ($0.freeSpace, $0.calls.free) = (nil, { _ in 0 }) }).run(), .stopped(.freeSpace(mustStay: stays)),
                       "the disk of the folder is asked")
        XCTAssertEqual(rig.maker(file, rig.settings { $0.step = 1 }).run(), .stopped(.badStep))
        let empty = PointerMapMaker(memory: rig.target, regions: [], libraries: Rig.libraries, file: file, settings: rig.settings())
        XCTAssertEqual(empty.run(), .stopped(.nothingToRead))
        XCTAssertEqual(rig.target.reads, reads, "none of these read anything")
    }

    func testADiskThatFailsIsTold() throws {
        let rig = Rig(seed: 6), file = file()
        let end = rig.maker(file, rig.settings { $0.calls.file.write = { _, _, _, _ in errno = ENOSPC; return -1 } }).run()
        XCTAssertEqual(end, .stopped(.file(.diskFull)))
        XCTAssertEqual(try PointerMapRig.inFolder(file), [])
    }

    func testMemoryHasABoundAndProgressIsSeenFromOutside() throws {
        let rig = Rig(seed: 7), file = file(), settings = rig.settings(), maker = rig.maker(file, settings), seen = Shared<[PointerMapProgress]>([])
        rig.target.onRead = { _ in seen.change { $0.append(maker.progress) } }
        XCTAssertTrue(maker.progress.all > 0 && maker.progress.done == 0)
        let numbers = try XCTUnwrap(Rig.made(maker.run()))
        rig.target.onRead = { _ in }
        XCTAssertTrue((1...settings.workers).contains(settings.buffers.peak), "one buffer for each worker")
        XCTAssertEqual(settings.buffers.live, 0)
        let peak = try XCTUnwrap(maker.writer).memory.peak
        XCTAssertGreaterThan(peak, 0)
        XCTAssertLessThanOrEqual(peak, settings.limits.memory)
        XCTAssertGreaterThan(numbers.size, UInt64(settings.limits.memory), "more than fits")
        XCTAssertTrue(seen.value.contains { $0.done > 0 && $0.done < $0.all && $0.pairs > 0 }, "on its way")
        XCTAssertFalse(seen.value.contains { $0.isWriting })
        XCTAssertEqual(numbers.size, PointerMap.size(ofPairs: UInt64(try PointerMap(opening: file).count)))
        XCTAssertTrue((1...8).contains(PointerMapSettings().workers))
    }
}
