import Darwin
import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolAppSide
@testable import ProcessMemoryToolCore
import ProsperAppStageCore
import XCTest

/// #3615: saved starts in the memory tool: what is taken, what a search makes of them, and that none is open after it. The program is made up.
final class ProcessMemoryToolStartsTests: XCTestCase {
    private typealias Tool = ProcessMemoryPointerPathsToolTests

    /// Another start of the program of that rig: each part lay elsewhere, and so did the value. The one-step way at 0x40 was right by chance: here
    /// it leads to another place.
    private struct Old {
        var program: UInt64 = 0x1_4000_0000, heap: UInt64 = 0x6100_0000_0000
        /// From the start of the heap.
        var object: UInt64 = 0x12000
        var path = "/Users/example/Secret", uuid: UUID?, mask: UInt64?, names: [PointerMapName] = []
        /// Pointers that lead to no way. They make the file longer, so it can be told from all others.
        var more = 100
        var target: UInt64 { heap + object }

        func pairs() -> [PointerPair] {
            func moved(_ address: UInt64) -> UInt64 {
                if address >= Tool.target - 0x40, address <= Tool.target { return target - (Tool.target - address) }
                return address >= Tool.heap ? address - Tool.heap + heap : address - MapMakerRig.program + program
            }
            let chance = Tool.data + 0x40
            return Tool.pointers.map { PointerPair(place: moved($0.key), value: $0.key == chance ? heap : moved($0.value)) }
                + (0..<more).map { PointerPair(place: heap + 0x18000 + UInt64($0) * 8, value: heap + 0x1F000) }
        }

        func write(_ folder: URL, mask: UInt64) throws -> URL {
            let file = folder.appendingPathComponent("\(UUID().uuidString).map"), page = MapMakerRig.page
            let writer = try PointerMapWriter(file: file, mask: self.mask ?? mask, limits: .init(memory: 8 << 20))
            try writer.add(pairs())
            try writer.finish(libraries: [PointerMapLibrary(entry: .init(name: "Secret", path: path, start: program, size: page, isProgram: true), uuid: uuid, isApple: false, segments: [
                .init(name: "__TEXT", start: program, length: page, access: [.read, .run]), .init(name: "__DATA", start: program + page, length: 2 * page, access: [.read, .write])])],
                              regions: [.init(start: program + page, length: 2 * page, tag: .other, access: [.read, .write]), .init(start: heap, length: 9 * page, tag: .heap, access: [.read, .write])], names: names)
            return file
        }
    }

    /// With its map made.
    private func rig(_ wish: MemoryMapWish = MemoryMapWish(), more: [(UInt64, UInt64)] = [], also: [ProgramModuleFound] = []) throws -> Tool.Rig {
        let rig = try Tool.Rig(tempDir(), more: more, also: also)
        try rig.makeMap(wish)
        return rig
    }

    private func handed(_ old: Old, _ rig: Tool.Rig) throws -> LabHanded { try LabHanded.taking(try old.write(tempDir(), mask: try XCTUnwrap(rig.work.map.made).mask)) }

    /// How many numbers of this process lead to a file without a name that is so long. Other rows make files of other lengths.
    private func open(_ size: UInt64) -> Int {
        (0..<getdtablesize()).count { number in
            var info = stat()
            return fstat(number, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 0 && UInt64(exactly: info.st_size) == size
        }
    }

    private func take(_ number: UInt32, _ old: Old, _ rig: Tool.Rig, _ handed: LabHanded? = nil) throws -> LabReply {
        try rig.work.answer(.takeStart(number, address: old.target, try handed ?? self.handed(old, rig)))
    }

    private func search(_ rig: Tool.Rig, _ starts: [UInt32] = [], most: Int = 1_000_000) throws -> LabReply { try rig.work.answer(.pathsStart(Tool.wish(most), starts: starts)) }

    private static let taken = LabReply.startTaken(isOtherBuild: false)
    private static var held: [[Int64]] { Tool.known.map(\.offsets).filter { $0 != [0x40] } }

    // MARK: what it is for

    func testATrueWayLivesAndOneByChanceDies() throws {
        let rig = try rig(), old = Old(), size: UInt64
        do {
            let handed = try handed(old, rig)
            size = handed.size
            XCTAssertEqual(try take(1, old, rig, handed), Self.taken)
            XCTAssertEqual(open(size), 2, "this row's own and the tool's clone")
        }
        XCTAssertEqual(open(size), 1)
        XCTAssertEqual(try search(rig, [1]), .started)
        XCTAssertEqual(rig.next(), Tool.found(4, .done))
        XCTAssertEqual(try rig.page()?.rows.map(\.offsets), Self.held)
        XCTAssertEqual(rig.work.paths.found?.results.starts, 2, "the list knows it")
        XCTAssertEqual(open(size), 0, "let go before the end is said")

        // The plain search of ever. And one that does not name a start lets it go too.
        XCTAssertEqual(try take(1, old, rig), Self.taken)
        XCTAssertEqual(try search(rig), .started)
        XCTAssertEqual(rig.next(), Tool.found(5, .done))
        XCTAssertEqual(try rig.page()?.rows.map(\.offsets), Tool.known.map(\.offsets))
        XCTAssertEqual(rig.work.paths.found?.results.starts, 1)
        XCTAssertEqual(open(size), 0)
        XCTAssertEqual(try search(rig, [1]), .refused(.noStart))
        XCTAssertEqual(rig.names(), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: rig.folder.appendingPathComponent("maps").path), [], "nothing has a name")
    }

    func testALimitAsksAsBeforeAndTheStartStaysUntilTheEnd() throws {
        for goesOn in [true, false] {
            let rig = try rig(), old = Old(more: 110), size: UInt64
            do {
                let handed = try handed(old, rig)
                size = handed.size
                XCTAssertEqual(try take(3, old, rig, handed), Self.taken)
            }
            XCTAssertEqual(try search(rig, [3], most: 2), .started)
            XCTAssertEqual(rig.next(), Tool.asks(1, 2))
            XCTAssertGreaterThan(open(size), 0)
            XCTAssertEqual(try take(4, old, rig), .refused(.pathsRun), "the end would let it go")
            XCTAssertEqual(try search(rig, [3]), .refused(.pathsRun))
            if goesOn { XCTAssertEqual(try rig.work.answer(.pathsAnswer(1, goOn: true)), .heard) } else { rig.work.cancel() }
            XCTAssertEqual(rig.next(), goesOn ? Tool.found(4, .done) : Tool.found(2, .paths))
            XCTAssertEqual(try rig.page()?.rows.count, goesOn ? 4 : 2, "what was found stays")
            XCTAssertEqual(open(size), 0)
        }
    }

    /// #3628: the starts went with the stop, so they are taken anew. It finds only what holds in them too.
    func testAStoppedSearchGoesOnWithTheSameStartsOnly() throws {
        let rig = try rig(), old = Old(more: 112), other = Old(more: 113)
        XCTAssertEqual(try take(1, old, rig), Self.taken)
        XCTAssertEqual(try search(rig, [1], most: 2), .started)
        XCTAssertEqual(rig.next(), Tool.asks(1, 2))
        XCTAssertEqual(try rig.work.answer(.pathsAnswer(1, goOn: false)), .heard)
        XCTAssertEqual(rig.next(), Tool.found(2, .paths))

        XCTAssertEqual(try rig.work.answer(.pathsGoOn(starts: [1])), .refused(.noStart))
        XCTAssertEqual(try rig.work.answer(.pathsGoOn()), .started)
        XCTAssertEqual(rig.next(), .pathsStopped(.otherStarts, limit: 0), "without them it would find more")
        XCTAssertEqual(try take(1, other, rig), Self.taken)
        XCTAssertEqual(try rig.work.answer(.pathsGoOn(starts: [1])), .started)
        XCTAssertEqual(rig.next(), .pathsStopped(.otherStarts, limit: 0))
        XCTAssertEqual(try rig.page()?.rows.count, 2, "the list is as it was")
    }

    func testAStoppedSearchGoesOnWithItsStarts() throws {
        let rig = try rig(), old = Old(more: 114), handed = try handed(old, rig)
        for part in 0..<2 {
            XCTAssertEqual(try take(1, old, rig, handed), Self.taken)
            XCTAssertEqual(try part == 0 ? search(rig, [1], most: 2) : rig.work.answer(.pathsGoOn(starts: [1])), .started)
            if part == 0 {
                XCTAssertEqual(rig.next(), Tool.asks(1, 2))
                XCTAssertEqual(try rig.work.answer(.pathsAnswer(1, goOn: false)), .heard)
            }
            XCTAssertEqual(rig.next(), part == 0 ? Tool.found(2, .paths) : Tool.found(4, .done))
            XCTAssertEqual(open(handed.size), 1, "this row's own: the tool has let go of its clone")
        }
        XCTAssertEqual(try rig.page()?.rows.map(\.offsets), Self.held)
        XCTAssertEqual(rig.work.paths.found?.results.starts, 2)
    }

    /// #3682: stopped at `most`, with one start or without.
    /// `same`: the start as it was handed in. Written anew it is another one.
    private func stopped(_ old: Old?, most: Int = 2, same: inout LabHanded?) throws -> Tool.Rig {
        let rig = try rig()
        if let old {
            same = try handed(old, rig)
            XCTAssertEqual(try take(1, old, rig, same), Self.taken)
        }
        XCTAssertEqual(try search(rig, old == nil ? [] : [1], most: most), .started)
        XCTAssertEqual(rig.next(), Tool.asks(1, UInt64(most)))
        XCTAssertEqual(try rig.work.answer(.pathsAnswer(1, goOn: false)), .heard)
        XCTAssertEqual(rig.next(), Tool.found(UInt64(most), .paths))
        XCTAssertNotNil(rig.restAt.value)
        XCTAssertTrue(rig.work.paths.hasRest)
        return rig
    }

    private func stopped(_ old: Old?) throws -> Tool.Rig {
        var same: LabHanded?
        return try stopped(old, same: &same)
    }

    /// #3682: in it is where the value was in that start.
    func testTheRestOfASearchWithStartsGoesWhenTheyAreForgotten() throws {
        let old = Old(more: 190), rig = try stopped(old)
        // Taken back after a search that came to nothing: nobody forgot them.
        XCTAssertEqual(try take(1, old, rig), Self.taken)
        XCTAssertEqual(try rig.work.answer(.letGoStarts(restToo: false)), .forgotten)
        XCTAssertTrue(rig.work.paths.hasRest)
        XCTAssertEqual(try rig.work.answer(.letGoStarts(restToo: true)), .forgotten)
        XCTAssertFalse(rig.work.paths.hasRest)
        XCTAssertEqual(try rig.page()?.rows.count, 2, "the list stays")
        XCTAssertEqual(try take(1, old, rig), Self.taken)
        XCTAssertEqual(try rig.work.answer(.pathsGoOn(starts: [1])), .refused(.restGone))
    }

    /// #3682: the first search, and one that goes on; each waits at its limit when they are forgotten.
    func testASearchWithStartsThatEndsAfterTheyWereForgottenKeepsNoRest() throws {
        for isMore in [false, true] {
            var same: LabHanded?
            let old = Old(more: isMore ? 191 : 192), rig = try isMore ? stopped(old, most: 1, same: &same) : rig(), limit: UInt64 = 2
            XCTAssertEqual(try take(1, old, rig, same), Self.taken)
            XCTAssertEqual(try isMore ? rig.work.answer(.pathsGoOn(starts: [1])) : search(rig, [1], most: 2), .started)
            XCTAssertEqual(rig.next(), Tool.asks(1, limit))
            XCTAssertEqual(try rig.work.answer(.letGoStarts(restToo: true)), .forgotten)
            XCTAssertEqual(rig.next(), Tool.found(limit, .paths))
            XCTAssertNil(rig.restAt.value, "and the window hears so")
            XCTAssertFalse(rig.work.paths.hasRest)
            XCTAssertEqual(try rig.page()?.rows.count, 2, "what was found stays")
            XCTAssertEqual(try rig.work.answer(.pathsGoOn()), .refused(.restGone))
            // The next one is not touched by it.
            XCTAssertEqual(try take(1, old, rig), Self.taken)
            XCTAssertEqual(try search(rig, [1], most: 2), .started)
            XCTAssertEqual(rig.next(), Tool.asks(1, 2))
            rig.work.cancel()
            XCTAssertEqual(rig.next(), Tool.found(2, .paths))
            XCTAssertTrue(rig.work.paths.hasRest)
        }
    }

    /// #3682: one that goes on and comes to nothing: what it went on from is gone too.
    func testForgettingWhileAStoppedSearchComparesAgainTakesItsRest() throws {
        var same: LabHanded?
        let old = Old(more: 193), rig = try stopped(old, same: &same), stop = ReadStop()
        rig.work.paths.onComparing = { stop.hold() }
        XCTAssertEqual(try take(1, old, rig, same), Self.taken)
        XCTAssertEqual(try rig.work.answer(.pathsGoOn(starts: [1])), .started)
        XCTAssertTrue(stop.waitUntilHeld())
        XCTAssertEqual(try rig.work.answer(.letGoStarts(restToo: true)), .forgotten)
        stop.letGo()
        XCTAssertEqual(rig.next(), .pathsStopped(.cancelled, limit: 0))
        XCTAssertFalse(rig.work.paths.hasRest)
        XCTAssertEqual(try rig.page()?.rows.count, 2)
    }

    /// #3682: also when it runs at that moment: it is not cancelled, and what it has left is its own.
    func testTheRestOfASearchWithoutStartsOutlivesForgetting() throws {
        let rig = try stopped(nil)
        XCTAssertEqual(try rig.work.answer(.letGoStarts(restToo: true)), .forgotten)
        XCTAssertTrue(rig.work.paths.hasRest)
        XCTAssertEqual(try rig.work.answer(.pathsGoOn()), .started)
        XCTAssertEqual(rig.next(), Tool.asks(1, 4))
        XCTAssertEqual(try rig.work.answer(.letGoStarts(restToo: true)), .forgotten)
        XCTAssertEqual(try rig.work.answer(.pathsAnswer(1, goOn: false)), .heard, "it still waits")
        XCTAssertEqual(rig.next(), Tool.found(4, .paths))
        XCTAssertNotNil(rig.restAt.value)
        XCTAssertEqual(try rig.work.answer(.pathsGoOn()), .started)
        XCTAssertEqual(rig.next(), Tool.found(5, .done))
        XCTAssertEqual(try rig.page()?.rows.map(\.offsets), Tool.known.map(\.offsets))
    }

    func testAnotherVersionAndAMissingLibraryAreTold() throws {
        let rig = try rig(also: [ProgramModuleFound(path: "/Users/example/libOwn.dylib", header: Tool.heap + 20 * MapMakerRig.page)]), old = Old(uuid: UUID(), more: 120)
        XCTAssertEqual(try take(1, old, rig), .startTaken(isOtherBuild: true))
        XCTAssertEqual(try search(rig, [1]), .started)
        XCTAssertEqual(rig.next(), .pathsFound(MemoryPathsFound(count: 4, end: .done, missing: 1, changed: 1)))
    }

    // MARK: what is refused

    func testWhatIsNoStartOfThisProgramIsRefusedAndNothingStaysOpen() throws {
        let rig = try rig(), mask = try XCTUnwrap(rig.work.map.made).mask, folder = tempDir(), good = Old(more: 130)
        XCTAssertEqual(try take(1, good, rig), Self.taken)
        let size = try handed(good, rig).size
        XCTAssertEqual(open(size), 1)
        func file(_ old: Old) throws -> [UInt8] { Array(try Data(contentsOf: try old.write(folder, mask: mask))) }
        let bad = Old(more: 131), all = try file(bad), long = UInt64(all.count)
        var named = bad, other = bad
        named.names = [PointerMapName(row: KeptID(number: 4), name: "Secret gold", address: bad.target)]
        other.path = "/Users/example/Other"
        let sizes = [long, try handed(named, rig).size, try handed(other, rig).size, long - 8, 4000]
        let rows: [(String, LabHanded, UInt64, LabNo)] = [
            ("another program", try handed(other, rig), bad.target, .otherProgram),
            ("an address in no region", try handed(bad, rig), 1, .notInMap), ("the last address", try handed(bad, rig), .max, .notInMap),
            ("names a person gave", try handed(named, rig), bad.target, .cannotTake),
            ("open for writing", try .madeUp(folder, all, mode: O_RDWR), bad.target, .cannotTake),
            ("has a name", try .madeUp(folder, all, keepsName: true), bad.target, .cannotTake),
            ("another length than told", LabHanded(size: long + 8, file: try handed(bad, rig).file), bad.target, .cannotTake),
            ("cut", try .madeUp(folder, Array(all.dropLast(8))), bad.target, .cannotTake),
            ("somebody else's words", try .madeUp(folder, [UInt8](repeating: 7, count: 4000)), bad.target, .cannotTake),
        ]
        let before = sizes.map(open)
        for (name, handed, address, want) in rows {
            XCTAssertEqual(try rig.work.answer(.takeStart(1, address: address, handed)), .refused(want), name)
            XCTAssertEqual(sizes.map(open), before, "\(name): only this row's own")
        }
        // The one that was there has its number still, and is the good one.
        XCTAssertEqual(open(size), 1)
        XCTAssertEqual(try search(rig, [1]), .started)
        XCTAssertEqual(rig.next(), Tool.found(4, .done))
    }

    func testNumbersGoFromOneToSixteenAndASecondTakesThePlaceOfTheFirst() throws {
        let rig = try rig(), old = Old(more: 140), handed = try handed(old, rig)
        for number in [0, 17, .max] as [UInt32] { XCTAssertFalse(LabCall.takeStart(number, address: 1, handed).fits, "\(number)") }
        for number in 1...16 as ClosedRange<UInt32> {
            XCTAssertTrue(LabCall.takeStart(number, address: 1, handed).fits)
            XCTAssertEqual(try take(number, old, rig, handed), Self.taken)
        }
        XCTAssertEqual(open(handed.size), 17)
        for number in [1, 16] as [UInt32] { XCTAssertEqual(try take(number, old, rig, handed), Self.taken) }
        XCTAssertEqual(open(handed.size), 17, "those before are gone")

        XCTAssertTrue(LabCall.pathsStart(Tool.wish(), starts: Array(1...16)).fits)
        for starts in [[1, 1], [2, 1, 2], Array(1...17)] as [[UInt32]] { XCTAssertFalse(LabCall.pathsStart(Tool.wish(), starts: starts).fits, "\(starts)") }
        for starts in [[0], [17], [1, 17]] as [[UInt32]] { XCTAssertEqual(try search(rig, starts), .refused(.noStart), "\(starts)") }
        XCTAssertEqual(open(handed.size), 17, "a refusal leaves them")
        // Which one it was: the same map twice.
        XCTAssertEqual(try search(rig, [5, 9]), .started)
        XCTAssertEqual(rig.next(), .pathsStopped(.sameStart, limit: 9))
        XCTAssertEqual(open(handed.size), 1)
    }

    func testTheLimitHoldsForAllOfThemTogether() throws {
        let rig = try rig(), old = Old(more: 150), handed = try handed(old, rig)
        XCTAssertEqual(rig.work.starts.mostBytes, 20 << 30)
        rig.work.starts.mostBytes = 2 * handed.size
        XCTAssertEqual(try take(1, old, rig, handed), Self.taken)
        XCTAssertEqual(try take(2, old, rig, handed), Self.taken)
        XCTAssertEqual(try take(3, old, rig, handed), .refused(.startsTooLarge))
        XCTAssertEqual(try take(2, old, rig, handed), Self.taken, "the one it replaces does not count")
        XCTAssertEqual(open(handed.size), 3, "those that are there stay")
        rig.work.starts.mostBytes = handed.size - 1
        XCTAssertEqual(try take(1, old, rig, handed), .refused(.startsTooLarge))
        rig.work.starts.mostBytes = 20 << 30
        rig.free.value = ScanLimits().mustStayFree - 1
        XCTAssertEqual(try take(3, old, rig, handed), .refused(.noFreeSpace))
        rig.free.value += 1
        XCTAssertEqual(try take(3, old, rig, handed), Self.taken)
        XCTAssertEqual(open(handed.size), 4)
    }

    // MARK: the comparison

    func testWhatCannotBeComparedIsSaidAndTheStartsAreGone() throws {
        let plain = try rig(), good = Old(more: 160), wide = Old(more: 163)   // each file of its own length, as they are counted by it
        var otherMask = Old(heap: 0x6200_0000_0000, more: 161)
        otherMask.mask = .max
        XCTAssertNotEqual(plain.work.map.made?.mask, .max)
        guard case .handed(let same) = try plain.work.answer(.handMap(Tool.target)) else { return XCTFail("no map") }
        // A pointer at a multiple of four only: that map was made with the smaller step.
        let fine = try rig(MemoryMapWish(step: 4), more: [(Tool.heap + 0x13004, Tool.heap)])
        for (rig, second, address, want) in [(plain, try handed(otherMask, plain), otherMask.target, MemoryPathsStop.otherMask), (plain, same, Tool.target, .sameStart),
                                             (fine, try handed(wide, fine), wide.target, .otherStep)] {
            let first = rig === fine ? Old(heap: 0x6300_0000_0000, more: 162) : good, size = try handed(first, rig).size
            if rig === plain { XCTAssertEqual(try take(4, first, rig), Self.taken) }
            XCTAssertEqual(try rig.work.answer(.takeStart(7, address: address, second)), Self.taken)
            XCTAssertEqual(try search(rig, rig === plain ? [4, 7] : [7]), .started, "the call does not compare")
            XCTAssertEqual(rig.next(), .pathsStopped(want, limit: 7))
            XCTAssertEqual(open(size), 0)
            XCTAssertEqual(try search(rig, [7]), .refused(.noStart))
            XCTAssertEqual(try search(rig), .started, "the next one begins")
            XCTAssertEqual(rig.next(), Tool.found(5, .done))
        }
    }

    func testEachFaultOfTheComparisonHasAWordOfItsOwn() {
        let all: [(PointerCompareFault, MemoryPathsStop, UInt64)] = [
            (.tooManyMaps, .tooManyStarts, 16), (.sameMap(0), .sameStart, 5), (.otherProgram(1), .otherProgram, 9), (.otherMask(0), .otherMask, 5), (.address(1), .startAddress, 9),
            (.otherStep(0), .otherStep, 5), (.cancelled, .cancelled, 0), (.sameMap(2), .sameStart, 0),
        ]
        for (fault, why, limit) in all {
            XCTAssertEqual(LabPaths.news(fault, [5, 9]), .pathsStopped(why, limit: limit))
            XCTAssertEqual(MemoryNews(.news(.pathsStopped(why, limit: limit))), .pathsStopped(words: PointerCompareWords.fault(fault), start: why.isOfStart ? Int(limit) : nil))
        }
        XCTAssertEqual(MemoryNews(.news(.pathsStopped(.freeSpace, limit: 5))), .pathsStopped(words: MemoryPathsStop.freeSpace.words(limit: 5)))
    }

    func testACancelWhileItComparesIsHeardAndSoIsTheEnd() throws {
        for isEnd in [false, true] {
            let rig = try rig(), old = Old(more: isEnd ? 170 : 171), stop = ReadStop(), size = try handed(old, rig).size
            rig.work.paths.onComparing = { stop.hold() }
            XCTAssertEqual(try take(1, old, rig), Self.taken)
            XCTAssertEqual(try search(rig, [1]), .started)
            XCTAssertTrue(stop.waitUntilHeld())
            XCTAssertTrue(rig.work.telling == nil)
            XCTAssertEqual(try search(rig), .refused(.pathsRun))
            XCTAssertEqual(try take(2, old, rig), .refused(.pathsRun))
            XCTAssertEqual(try rig.work.answer(.pathsAnswer(1, goOn: true)), .refused(.noLimit))
            if isEnd { rig.work.clear() } else { rig.work.cancel() }
            stop.letGo()
            XCTAssertEqual(rig.next(), .pathsStopped(.cancelled, limit: 0))
            XCTAssertEqual(open(size), 0)
            XCTAssertEqual(rig.names(), [])
            guard !isEnd else { continue }
            rig.work.paths.onComparing = {}
            XCTAssertEqual(try take(1, old, rig), Self.taken)
            XCTAssertEqual(try search(rig, [1]), .started)
            XCTAssertEqual(rig.next(), Tool.found(4, .done))
        }
    }

    func testAClosedProgramHoldsNoStartAndTakesNone() throws {
        let rig = try rig(), old = Old(more: 180), handed = try handed(old, rig)
        XCTAssertEqual(try take(1, old, rig, handed), Self.taken)
        XCTAssertEqual(open(handed.size), 2)
        rig.work.clear()
        XCTAssertEqual(open(handed.size), 1)
        XCTAssertEqual(try take(1, old, rig, handed), .refused(.cannotTake))
        XCTAssertEqual(open(handed.size), 1)
    }

    // MARK: the way there

    func testTheWordsAndTheFileOfTheCall() throws {
        let ends = try XCTUnwrap(StagePipe.pair()), out = LabOutbox()
        defer { close(ends.prosper); close(ends.helper) }
        let handed = try LabHanded.madeUp(tempDir(), [UInt8](repeating: 7, count: 201)), call = LabMessage.call(7, .takeStart(2, address: 0x0102030405060708, handed))
        XCTAssertEqual(LabWire.frame(call), [0, 0, 0, 27, 21, 5, 0, 0, 0, 7, 27, 0, 0, 0, 2, 1, 2, 3, 4, 5, 6, 7, 8, 0, 0, 0, 0, 0, 0, 0, 201])
        XCTAssertEqual(LabWire.frame(.reply(1, .startTaken(isOtherBuild: true))), [0, 0, 0, 8, 21, 6, 0, 0, 0, 1, 20, 1])
        let wish = MemoryPathsWish(target: 1), bare = LabWire.frame(.call(1, .pathsStart(wish))), two = LabWire.frame(.call(1, .pathsStart(wish, starts: [3, 4])))
        XCTAssertEqual(bare.last, 0)
        XCTAssertEqual(Array(two.dropFirst(4)), Array(bare.dropFirst(4).dropLast()) + [2, 0, 0, 0, 3, 0, 0, 0, 4])
        XCTAssertEqual([LabNo.otherProgram, .cannotTake, .startsTooLarge, .noFreeSpace, .noStart].map(\.rawValue), [34, 35, 36, 37, 38])
        XCTAssertFalse(LabCall.takeStart(1, address: 1, handed).isOnlyReading)
        XCTAssertEqual("\(LabCall.takeStart(1, address: 0xABCDEF, handed))", "LabCall(takeStart, 1, a file of 201 bytes)", "no address")

        XCTAssertTrue(out.send(.call(1, .handPaths), to: ends.prosper) && out.send(call, to: ends.prosper) && out.send(.call(8, .handPaths), to: ends.prosper))
        XCTAssertEqual(open(201), 1, "it went, so it is not held for that any more")
        do {
            var decoder = LabDecoder(longest: LabWire.longestCall), got: [LabMessage] = []
            while case .load(let load) = StagePipe.receiveLoad(ends.helper) {
                decoder.push(load)
                while let message = try decoder.next() { got.append(message) }
            }
            XCTAssertEqual(got.count, 3)
            guard case .call(7, .takeStart(2, 0x0102030405060708, let came))? = got.dropFirst().first else { return XCTFail("\(got)") }
            XCTAssertEqual(came.size, 201)
            XCTAssertTrue(came.isRight)
            XCTAssertEqual(open(201), 2)
        }
        XCTAssertEqual(open(201), 1)

        // Without its file, with a call that has none, and a number there is not.
        for (name, frame, file) in [("no file", LabWire.frame(call), nil), ("another call", two, handed.file),
                                    ("number 17", LabWire.frame(.call(1, .takeStart(17, address: 1, handed))), handed.file), ("number 0", LabWire.frame(.call(1, .takeStart(0, address: 1, handed))), handed.file)] as [(String, [UInt8], StageFile?)] {
            var decoder = LabDecoder(longest: LabWire.longestCall)
            decoder.push(StageLoad(bytes: frame, cargo: file.map(StageCargo.one) ?? .none))
            XCTAssertThrowsError(try decoder.next(), name) { XCTAssertEqual($0 as? StageDecoder.Problem, .payload, name) }
        }
        // It waits, and the end comes.
        XCTAssertTrue(out.send(.reply(1, .pieces([[UInt8](repeating: 7, count: 1 << 20)])), to: ends.prosper))
        XCTAssertTrue(out.send(.call(9, .takeStart(1, address: 1, try LabHanded.madeUp(tempDir(), [UInt8](repeating: 7, count: 202)))), to: ends.prosper))
        XCTAssertEqual(open(202), 1)
        out.close()
        XCTAssertEqual(open(202), 0)
    }

    func testProsperHandsOverOnlyAFileAsItShouldBeAndHearsTheAnswer() throws {
        let folder = tempDir(), handed = try LabHanded.madeUp(folder, [UInt8](repeating: 7, count: 203)), tool = ProcessMemoryToolClientTests.MadeUp()
        func said(_ number: Int, _ handed: LabHanded) -> Shared<Result<MemoryAnswer, MemoryNo>?> {
            let got = Shared<Result<MemoryAnswer, MemoryNo>?>(nil)
            tool.client.takeStart(number, address: 5, handed) { got.value = $0 }
            return got
        }
        func wait(_ got: Shared<Result<MemoryAnswer, MemoryNo>?>) -> Result<MemoryAnswer, MemoryNo>? {
            let end = Date(timeIntervalSinceNow: 60)
            while got.value == nil, Date() < end { usleep(1000) }
            return got.value
        }
        XCTAssertEqual(wait(said(1, handed)), .failure(.notOpen))
        try tool.open()
        for number in [0, 17, -1, .max] { XCTAssertEqual(wait(said(number, handed)), .failure(.noStart), "\(number)") }
        for wrong in [try LabHanded.madeUp(folder, mode: O_RDWR), try .madeUp(folder, keepsName: true), LabHanded(size: 9, file: handed.file)] { XCTAssertEqual(wait(said(1, wrong)), .failure(.cannotTake)) }
        for (reply, want) in [(LabReply.startTaken(isOtherBuild: true), Result<MemoryAnswer, MemoryNo>.success(.startTaken(isOtherBuild: true))), (.refused(.otherProgram), .failure(.otherProgram))] {
            let got = said(16, handed)
            // The first word since it is open: nothing of the wrong ones went out.
            guard case .call(let number, .takeStart(16, 5, let came))? = try tool.next() else { return XCTFail("no call") }
            XCTAssertTrue(came.isRight)
            tool.say([.reply(number, reply)])
            XCTAssertEqual(wait(got), want)
        }
        let got = said(1, handed)
        guard case .call(let number, .takeStart)? = try tool.next() else { return XCTFail("no call") }
        tool.say([.reply(number, .started)])
        XCTAssertEqual(tool.events.end, .ended(.broken), "no answer to this")
        XCTAssertEqual(wait(got), .failure(.over))
        tool.close()
        XCTAssertTrue(handed.isRight, "Prosper's own stays for the next tool")

        let wish = MemoryPathsWish(target: 9)
        XCTAssertEqual(try LabCall.of(.findPaths(wish, starts: [2, 16])), .pathsStart(wish, starts: [2, 16]))
        for starts in [[0], [17], [-1], [1, 1], [.max]] {
            XCTAssertThrowsError(try LabCall.of(.findPaths(wish, starts: starts)), "\(starts)") { XCTAssertEqual($0 as? MemoryNo, .noStart) }
        }
    }

    /// #3617
    func testForgettingLetsGoOfEachStart() throws {
        let rig = try rig(), size: UInt64
        do {
            let file = try handed(Old(), rig)
            size = file.size
            let before = open(size)
            XCTAssertEqual(try take(3, Old(), rig, file), .startTaken(isOtherBuild: false))
            XCTAssertEqual(open(size), before + 1)
            XCTAssertEqual(try rig.work.answer(.letGoStarts(restToo: false)), .forgotten)
            XCTAssertEqual(open(size), before)
        }
        XCTAssertEqual(try search(rig, [3]), .refused(.noStart))
    }
}
