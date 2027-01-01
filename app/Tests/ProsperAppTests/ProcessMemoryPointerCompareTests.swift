import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3479: paths of one start of a program that have to end right in saved maps of other starts too. All programs are made up.
final class ProcessMemoryPointerCompareTests: XCTestCase {
    private lazy var folder = tempDir("compare").appendingPathComponent("maps")

    /// Where everything lay in one start. Each part moves by a distance of its own.
    private struct Start {
        var program: UInt64 = 0x10_0000, own: UInt64 = 0x20_0000, heap: UInt64 = 0x40_0000
        /// Of the object with the value, from the start of the heap: another place at each start.
        var object: UInt64 = 0x5000
        /// The value.
        var target: UInt64 { heap + object + 8 }
        var hasB = true, hasC = true, hasD = true
        var programPath = "/Users/example/Game", ownUUID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")
        var hasOwn = true, hasOwnTwice = false, ownData = "__DATA", ownLength: UInt64 = 0xFFC0
        var mask = PointerMapSettings.addressBits, more: [(UInt64, UInt64)] = [], names: [PointerMapName] = []

        var libraries: [PointerMapLibrary] {
            func library(_ path: String, _ start: UInt64, _ uuid: UUID?, isProgram: Bool, _ data: String, _ length: UInt64) -> PointerMapLibrary {
                PointerMapLibrary(entry: .init(name: String(path.split(separator: "/").last ?? ""), path: path, start: start, size: 0x1_0000, isProgram: isProgram),
                                  uuid: uuid, isApple: false, segments: [
                                      .init(name: "__CONST", start: start, length: 0x40, access: .read),
                                      .init(name: data, start: start + 0x40, length: length, access: [.read, .write])])
            }
            let game = library(programPath, program, nil, isProgram: true, "__DATA", 0xFFC0)
            let own = library("/Users/example/libOwn.dylib", own, ownUUID, isProgram: false, ownData, ownLength)
            // The order differs from start to start, so a number of one map means something else in another.
            let all = (hasOwn ? [own] : []) + (hasOwnTwice ? [own] : [])
            return program < 0x10_8000 ? all + [game] : [game] + all
        }

        var regions: [PointerMapRegion] {
            [(program, 0x1_0000), (own, 0x1_0000), (heap, 0x10_0000)].map {
                .init(start: $0.0, length: $0.1, tag: .other, access: [.read, .write])
            }
        }

        /// A: two steps from the program, in every start. B: two steps from the library. C: one step. D: two steps, and
        /// where it is not right the last pointer is missing altogether.
        var pairs: [PointerPair] {
            let object = heap + object, elsewhere = heap + 0xF000
            var pairs = [(program + 0x50, heap + 0x1000), (heap + 0x1020, object),
                         (own + 0x58, heap + 0x2000), (heap + 0x2010, hasB ? object : elsewhere),
                         (program + 0x70, hasC ? object : elsewhere), (program + 0x90, heap + 0x3000)]
            if hasD { pairs.append((heap + 0x3018, object)) }
            return SearchRig.pairs(pairs + more)
        }
    }

    private static let first = Start()
    private static let second = Start(program: 0x51_4000, own: 0x29_0000, heap: 0x940_0000, object: 0x9000, hasC: false, hasD: false)
    private static let third = Start(program: 0x73_8000, own: 0x91_0000, heap: 0x1240_0000, object: 0x6100, hasB: false, hasC: false, hasD: false)

    private func map(_ start: Start) throws -> PointerMap { try map(start.pairs, start.libraries, start.regions, start.names, mask: start.mask) }

    private func map(_ pairs: [PointerPair], _ libraries: [PointerMapLibrary], _ regions: [PointerMapRegion], _ names: [PointerMapName] = [],
                     mask: UInt64 = .max) throws -> PointerMap {
        let file = folder.appendingPathComponent("\(UUID().uuidString).map")
        let writer = try PointerMapWriter(file: file, mask: mask, limits: .init(memory: 8 << 20))
        try writer.add(pairs)
        try writer.finish(libraries: libraries, regions: regions, names: names)
        return try PointerMap(opening: file)
    }

    private func compared(_ start: Start) throws -> PointerCompareMap { PointerCompareMap(try map(start), address: start.target) }

    private func alone(_ search: PointerSearch) -> (paths: [PointerPath], outcome: PointerSearchOutcome) {
        var paths: [PointerPath] = []
        let outcome = search.run { paths.append($0); return true }
        return (paths, outcome)
    }

    /// The letters of the chains, by where they start.
    private func letters(_ paths: [PointerPath], _ map: PointerMap) -> String {
        let known = [0x10_0050: "A", 0x20_0058: "B", 0x10_0070: "C", 0x10_0090: "D"] as [UInt64: String]
        return paths.map { map.address(of: $0.start).flatMap { known[$0] } ?? "?" }.sorted().joined()
    }

    // MARK: What counts

    func testAPathHasToEndRightInEveryMap() throws {
        let one = try map(Self.first), two = try compared(Self.second), three = try compared(Self.third)
        let from = PointerSearchBranch(address: Self.first.target), plain = alone(try PointerSearch(one, from: from))
        XCTAssertEqual(letters(plain.paths, one), "ABCD")
        XCTAssertEqual(plain.outcome.progress.thrownAway, [])
        for (maps, wanted, thrownAway) in [([], "ABCD", []), ([two], "AB", [2]), ([three], "A", [3]), ([two, three], "A", [2, 1]),
                                           ([three, two], "A", [3, 0])] as [([PointerCompareMap], String, [Int])] {
            let search = try PointerSearch(try PointerComparison(one, with: maps), from: from), got = alone(search)
            XCTAssertEqual(letters(got.paths, one), wanted)
            XCTAssertTrue(got.paths == plain.paths.filter(got.paths.contains), "another order")
            XCTAssertEqual(got.outcome.end, .done)
            XCTAssertEqual(got.outcome.progress.thrownAway, thrownAway, wanted)
            XCTAssertEqual(got.outcome.progress.found, 4)
            XCTAssertEqual(got.outcome.progress.paths, wanted.count)
            XCTAssertEqual(got.outcome.progress.addresses, plain.outcome.progress.addresses)
            XCTAssertEqual(got.outcome.progress.questions > plain.outcome.progress.questions, !maps.isEmpty)
        }
        // The most paths are those that are given, whatever was thrown away before.
        let limited = alone(try PointerSearch(try PointerComparison(one, with: [three]), from: from, settings: SearchRig.settings { $0.mostPaths = 1 }))
        XCTAssertEqual(letters(limited.paths, one), "A")
        XCTAssertEqual(limited.outcome.end, .limit)
        // The value lay elsewhere in the other start: nothing leads there.
        let wrong = PointerCompareMap(two.map, address: two.address + 8)
        XCTAssertEqual(alone(try PointerSearch(try PointerComparison(one, with: [wrong]), from: from)).outcome.progress.thrownAway, [4])
    }

    func testWhatIsNotInTheOtherMapDoesNotCountAndAnotherVersionIsTold() throws {
        let one = try map(Self.first), own = try XCTUnwrap(one.libraries.firstIndex { !$0.entry.isProgram })
        let rows: [(String, (inout Start) -> Void, String, missing: [Int], changed: [Int])] = [
            ("all there", { _ in }, "AB", [], []),
            ("no library", { $0.hasOwn = false }, "A", [own], []),
            ("there twice", { $0.hasOwnTwice = true }, "A", [own], []),
            ("no segment", { $0.ownData = "__OTHER" }, "A", [], []),
            // The start is 0x18 bytes into it.
            ("shorter", { $0.ownLength = 0x18 }, "A", [], []),
            ("just long enough", { $0.ownLength = 0x19 }, "AB", [], []),
            ("another version", { $0.ownUUID = UUID() }, "AB", [], [own]),
        ]
        for (what, change, wanted, missing, changed) in rows {
            var start = Self.second
            change(&start)
            let comparison = try PointerComparison(one, with: [try compared(start)])
            XCTAssertEqual(letters(alone(try PointerSearch(comparison, from: .init(address: Self.first.target))).paths, one), wanted, what)
            XCTAssertEqual(comparison.matches.map(\.missing), [missing], what)
            XCTAssertEqual(comparison.matches.map(\.changed), [changed], what)
        }
    }

    // MARK: What is refused

    func testEachRefusalHasItsReasonAndItsMap() throws {
        let one = try map(Self.first), two = try compared(Self.second)
        func refused(_ others: [PointerCompareMap], _ wanted: PointerCompareFault?, in map: PointerMap? = nil, line: UInt = #line) {
            var fault: PointerCompareFault?
            do throws(PointerCompareFault) { _ = try PointerComparison(map ?? one, with: others) } catch { fault = error }
            XCTAssertEqual(fault, wanted, line: line)
        }
        func third(_ change: (inout Start) -> Void) throws -> PointerCompareMap {
            var start = Self.third
            change(&start)
            return try compared(start)
        }
        refused([two, try compared(Self.third)], nil)
        // The same: the searched one, the same object, and a copy of the file.
        refused([PointerCompareMap(one, address: Self.first.target)], .sameMap(0))
        refused([two, two], .sameMap(1))
        let file = folder.appendingPathComponent("b.map"), copy = folder.appendingPathComponent("c.map")
        let writer = try PointerMapWriter(file: file, mask: Self.second.mask)
        try writer.add(Self.second.pairs)
        try writer.finish(libraries: Self.second.libraries, regions: Self.second.regions, names: [])
        try FileManager.default.copyItem(at: file, to: copy)
        refused([PointerCompareMap(try PointerMap(opening: file), address: Self.second.target),
                 PointerCompareMap(try PointerMap(opening: copy), address: Self.second.target)], .sameMap(1))

        refused([two, try third { $0.programPath = "/Users/example/Other" }], .otherProgram(1))
        refused([two, try third { $0.mask = .max }], .otherMask(1))
        let end = Self.second.heap + 0x10_0000
        refused([PointerCompareMap(two.map, address: end - 1)], nil)
        refused([PointerCompareMap(two.map, address: end)], .address(0))

        // A pointer at a multiple of four: that map was made with the smaller step.
        var fine = Self.first
        fine.more = [(fine.heap + 0x4004, fine.heap)]
        let odd = try third { $0.more = [($0.heap + 0x4004, $0.heap)] }
        refused([odd, two], .otherStep(1), in: try map(fine))
        refused([odd], nil, in: try map(fine))
        refused([odd, two], nil)

        // Sixteen are allowed.
        let many = try (0..<17).map { number in try third { $0.heap += UInt64(number) << 24 } }
        refused(Array(many.prefix(16)), nil)
        refused(many, .tooManyMaps)

        let all: [PointerCompareFault] = [.tooManyMaps, .sameMap(0), .otherProgram(0), .otherMask(0), .address(0), .otherStep(0), .cancelled]
        XCTAssertEqual(Set(all.map(PointerCompareWords.fault)).count, all.count)
    }

    // MARK: Many paths

    /// Everything of a made-up program moved, each part by another distance; one pointer in five leads elsewhere now.
    private func moved(_ pairs: [PointerPair], seed: UInt64) throws -> (map: PointerMap, held: [UInt64: UInt64], move: (UInt64) -> UInt64) {
        let parts: [(start: UInt64, by: UInt64)] = [(SearchRig.program, seed << 32), (SearchRig.own, seed << 33), (SearchRig.apple, seed << 34),
                                                    (SearchRig.heap, seed << 35)]
        func move(_ address: UInt64) -> UInt64 {
            guard address < SearchRig.heap + 0x1000_0000 else { return address }
            return address + (parts.last { $0.start <= address }?.by ?? 0)
        }
        var random = PointerMapSeed(state: seed), held: [UInt64: UInt64] = [:]
        let new = pairs.map { pair in
            PointerPair(place: move(pair.place), value: move(pair.value) &+ (random.next() % 5 == 0 ? 0x100 : 0))
        }
        for pair in new { held[pair.place] = min(held[pair.place] ?? .max, pair.value) }
        let libraries = SearchRig.libraries.map { library in
            PointerMapLibrary(entry: .init(name: library.entry.name, path: library.entry.path, start: move(library.entry.start),
                                           size: library.entry.size, isProgram: library.entry.isProgram),
                              uuid: library.uuid, isApple: library.isApple, segments: library.segments.map {
                                  .init(name: $0.name, start: move($0.start), length: $0.length, access: $0.access)
                              })
        }
        let regions = SearchRig.regions.map { PointerMapRegion(start: move($0.start), length: $0.length, tag: $0.tag, access: $0.access) }
            .sorted { $0.start < $1.start }
        return (try map(new, libraries, regions), held, move)
    }

    /// Against following every path by hand, alone and with one worker and with eight.
    func testAnyNumberOfWorkersGivesWhatFollowingByHandGives() throws {
        let pairs = SearchRig.some(900, seed: 1), one = try map(pairs, SearchRig.libraries, SearchRig.regions)
        let others = try [moved(pairs, seed: 5), moved(pairs, seed: 9)], target = SearchRig.heap + 0x600
        let comparison = try PointerComparison(one, with: others.map { PointerCompareMap($0.map, address: $0.move(target)) })
        XCTAssertEqual(comparison.starts, 3)
        let settings = SearchRig.settings { ($0.depth, $0.largestOffset, $0.startsInAppleLibraries, $0.stopsAtStart) = (5, 256, true, false) }
        let plain = alone(try PointerSearch(one, from: .init(address: target), settings: settings)).paths

        var thrownAway = [0, 0]
        let wanted = plain.filter { path in
            guard let start = one.address(of: path.start) else { return false }
            for (number, other) in others.enumerated() {
                var at: UInt64? = other.move(start)
                for offset in path.offsets { at = at.flatMap { other.held[$0] }.map { $0 &+ UInt64(bitPattern: offset) } }
                if at != other.move(target) {
                    thrownAway[number] += 1
                    return false
                }
            }
            return true
        }
        XCTAssertGreaterThan(wanted.count, 20)
        XCTAssertGreaterThan(thrownAway.min() ?? 0, 20)

        let search = try PointerSearch(comparison, from: .init(address: target), settings: settings), single = alone(search)
        XCTAssertTrue(single.paths == wanted, "other paths")
        XCTAssertEqual(single.outcome.progress.thrownAway, thrownAway)
        for workers in [1, 8] {
            let crew = PointerSearchCrew(search, workers: workers)
            var paths: [PointerPath] = [], before = [0, 0]
            let outcome = try crew.run(progress: { now in
                XCTAssertTrue(zip(before, now.thrownAway).allSatisfy { $0 <= $1 }, "goes back")
                before = now.thrownAway
            }, found: { paths += $0; return true })
            XCTAssertEqual(paths.count, wanted.count, "\(workers)")
            XCTAssertTrue(Set(paths) == Set(wanted), "\(workers): other paths")
            XCTAssertEqual(outcome.end, .done)
            XCTAssertEqual(outcome.progress.thrownAway, thrownAway, "\(workers)")
            XCTAssertEqual(outcome.progress.found, plain.count, "\(workers)")
            XCTAssertEqual(outcome.progress.questions, single.outcome.progress.questions, "\(workers)")
        }
    }

    /// 1600 paths of two steps, right in both other maps: 6400 questions more, and they count for the looks at the cancel.
    func testQuestionsToTheOtherMapsCountAndACancelIsSeenBetweenThem() throws {
        let pairs = SearchRig.tree([40, 40]), one = try map(pairs, SearchRig.libraries, SearchRig.regions), target = SearchRig.heap + 8
        func shifted(_ by: UInt64) throws -> PointerCompareMap {
            let heap = pairs.map { PointerPair(place: $0.place < SearchRig.heap ? $0.place : $0.place + by, value: $0.value + by) }
            return PointerCompareMap(try map(heap, SearchRig.libraries, SearchRig.regions), address: target + by)
        }
        let from = PointerSearchBranch(address: target), settings = SearchRig.settings { ($0.depth, $0.offsetsPerStep) = (2, nil) }
        let plain = alone(try PointerSearch(one, from: from, settings: settings))
        let comparison = try PointerComparison(one, with: [try shifted(0x10_0000), try shifted(0x20_0000)])
        let search = try PointerSearch(comparison, from: from, settings: settings), whole = alone(search)
        XCTAssertEqual(plain.paths.count, 1600)
        XCTAssertTrue(whole.paths == plain.paths)
        XCTAssertEqual(whole.outcome.progress.questions, plain.outcome.progress.questions + 6400)
        // The program lies at the same address in all three.
        XCTAssertEqual(comparison.starts, 1)

        var looks = 0, seen: [Int] = []
        _ = search.run(isCancelled: { looks += 1; return false }, progress: { seen.append($0.questions) }, found: { _ in true })
        XCTAssertGreaterThan(looks, 3)
        for (before, after) in zip(seen, seen.dropFirst()) { XCTAssertLessThanOrEqual(after - before, PointerSearch.patience + 6) }
        for look in 1...max(looks, 1) {
            var number = 0, paths: [PointerPath] = []
            let outcome = search.run(isCancelled: { number += 1; return number == look }, found: { paths.append($0); return true })
            XCTAssertEqual(outcome.end, .cancelled, "look \(look)")
            XCTAssertTrue(paths == Array(whole.paths.prefix(paths.count)), "look \(look)")
            XCTAssertEqual(paths.isEmpty, look <= 2, "look \(look)")
        }

        // Several workers, one path at a time: with the first one much is left.
        let crew = PointerSearchCrew(search, workers: 8, limits: .init(piece: 1, pieces: 1))
        var paths: [PointerPath] = []
        let outcome = try crew.run { paths += $0; crew.cancel(); return true }
        XCTAssertEqual(outcome.end, .cancelled)
        XCTAssertTrue(!paths.isEmpty && Set(paths).isSubset(of: Set(whole.paths)))
        XCTAssertEqual(crew.seen.threads, 0)
    }

    // MARK: Rows of the list, and how many starts

    func testARowsAddressComesFromTheMapAndAFileTellsTheStarts() throws {
        var start = Self.second
        start.names = [.init(row: KeptID(number: 4), name: "Secret gold", address: start.target)]
        let one = try map(Self.first), other = try map(start)
        XCTAssertTrue(PointerCompareMap(other, row: KeptID(number: 5)) == nil)
        let row = try XCTUnwrap(PointerCompareMap(other, row: KeptID(number: 4)))
        XCTAssertEqual(row.address, Self.second.target)
        let comparison = try PointerComparison(one, with: [row, try compared(Self.third)])
        XCTAssertEqual(comparison.starts, 3)
        XCTAssertEqual(try PointerComparison(one, with: []).starts, 1)
        for thing in [row, comparison, comparison.maps, comparison.matches] as [Any] {
            var dumped = ""
            dump(thing, to: &dumped)
            for text in ["\(thing)", String(reflecting: thing), dumped] { XCTAssertFalse(text.contains("example") || text.contains("address")) }
        }

        let file = tempDir().appendingPathComponent("paths/a.paths")
        // 0 is what stands in a file from before.
        for (starts, wanted) in [(comparison.starts, 3), (1, 1), (0, nil), (-1, nil), (.max, Int(UInt32.max))] as [(Int, Int?)] {
            let writer = try PointerResultsWriter(file: file, map: one, target: Self.first.target, settings: PointerSearchSettings(), starts: starts,
                                                  limits: .init(free: 0))
            try writer.finish(.done)
            XCTAssertEqual(try PointerResults(opening: file).starts, wanted)
        }
        let writer = try PointerResultsWriter(file: file, map: one, target: 0, settings: PointerSearchSettings(), limits: .init(free: 0))
        try writer.finish(.done)
        XCTAssertEqual(try PointerResults(opening: file).starts, 1)
    }

    // MARK: Measured, not judged

    func testHowLongAMillionPairsAndTwoMapsTake() throws {
        guard ProcessInfo.processInfo.environment["PROSPER_HEAVY_TESTS"] == "1" else { throw XCTSkip("heavy only") }
        let (one, targets) = try SearchRig.million(folder.appendingPathComponent("million.map")), clock = ContinuousClock()
        let others = try [moved(Array(one.pairs(pointingInto: 0...UInt64.max)), seed: 5), moved(Array(one.pairs(pointingInto: 0...UInt64.max)), seed: 9)]
        for (number, target) in targets.enumerated() {
            var comparison: PointerComparison?
            let made = try clock.measure {
                comparison = try PointerComparison(one, with: others.map { PointerCompareMap($0.map, address: $0.move(target)) })
            }
            let settings = SearchRig.settings { $0.depth = 7 }, from = PointerSearchBranch(address: target)
            for (what, search) in [("alone", try PointerSearch(one, from: from, settings: settings)),
                                   ("two maps", try PointerSearch(try XCTUnwrap(comparison), from: from, settings: settings))] {
                for workers in [1, 8] {
                    var outcome: PointerSearchCrewOutcome?
                    let time = try clock.measure { outcome = try PointerSearchCrew(search, workers: workers).run { _ in true } }
                    let now = outcome?.progress
                    print("COMPARE target \(number), \(what) (made in \(made)), \(workers) workers: \(now?.questions ?? 0) questions, "
                        + "\(now?.paths ?? 0) paths, thrown away \(now?.thrownAway ?? []), \(time)")
                }
            }
        }
    }
}
