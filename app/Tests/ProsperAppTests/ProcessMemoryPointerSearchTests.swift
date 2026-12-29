import Foundation
@testable import ProcessMemoryCore
import XCTest

final class ProcessMemoryPointerSearchTests: XCTestCase {
    private func file(_ label: String = #function) -> URL { tempDir(label).appendingPathComponent("maps/a.map") }

    /// All paths, each followed: the start's address, then the offsets. Fails for one that does not end at the target.
    private func paths(_ map: PointerMap, to target: UInt64, _ settings: PointerSearchSettings,
                       _ what: String = "", line: UInt = #line) throws -> [[Int64]] {
        let search = try PointerSearch(map, from: .init(address: target), settings: settings)
        var all: [[Int64]] = [], wrong = 0
        let outcome = search.run { path in
            let start = map.address(of: path.start)
            var at = start
            for offset in path.offsets {
                at = at.flatMap { map.value(at: $0) }.flatMap { UInt64(exactly: Int128($0) + Int128(offset)) }
            }
            if at != target { wrong += 1 }
            all.append([Int64(start ?? 0)] + path.offsets)
            return true
        }
        XCTAssertEqual(wrong, 0, "\(what): paths that lead elsewhere", line: line)
        XCTAssertEqual(outcome.end, .done, what, line: line)
        XCTAssertEqual(outcome.progress.paths, all.count, what, line: line)
        XCTAssertEqual(outcome.progress.share, 1, what, line: line)
        XCTAssertEqual(Set(all).count, all.count, "\(what): one twice", line: line)
        return all
    }

    // MARK: Against a slow and simple search

    func testEachSettingAndMixturesGiveWhatASlowSearchGives() throws {
        let rows = SearchRig.rows()
        var found = 0, empty = 0, saved = 0
        for seed in 0..<3 as Range<UInt64> {
            let pairs = SearchRig.some(160, seed: 100 + seed), map = try SearchRig.map(pairs, file("map\(seed)"))
            let targets = SearchRig.targets(pairs, seed: seed)
            for (at, target) in targets.enumerated() {
                for (name, change) in rows {
                    let what = "map \(seed), target \(at), \(name)"
                    var settings = SearchRig.near
                    change(&settings)
                    XCTAssertTrue(settings.faults.isEmpty, what)
                    let fast = try paths(map, to: target, settings, what)
                    XCTAssertTrue(fast.sorted { $0.lexicographicallyPrecedes($1) } == SearchRig.slow(pairs, to: target, settings), what)
                    found += fast.count
                    if fast.isEmpty { empty += 1 }
                    if name == "defaults" { saved += fast.count }
                }
            }
        }
        print("SEARCH against the slow one: \(found) paths, \(empty) of \(rows.count * 9) empty, \(saved) with the defaults")
        XCTAssertGreaterThan(found, 4000)
        XCTAssertLessThan(empty, rows.count * 6)
    }

    // MARK: Built by hand

    func testBuiltMaps() throws {
        let p = SearchRig.program, o = SearchRig.own, a = SearchRig.apple, h = SearchRig.heap, far: UInt64 = 0x1_0000
        typealias Change = (inout PointerSearchSettings) -> Void
        // A place in the program, then h + far, h + 2 far and so on; offsets 8, 16, 24...
        func chain(_ steps: Int) -> ([(UInt64, UInt64)], UInt64, [Int64]) {
            var pairs: [(UInt64, UInt64)] = [], at = p + 0x50
            for step in 1...steps {
                pairs.append((at, h + UInt64(step) * far))
                at = h + UInt64(step) * far + UInt64(step) * 8
            }
            return (pairs, at, [Int64(p + 0x50)] + (1...steps).map { Int64($0) * 8 })
        }
        var rows: [(String, [(UInt64, UInt64)], UInt64, Change, [[Int64]])] = []
        for steps in 1...6 {
            let (pairs, target, path) = chain(steps)
            rows.append(("chain of \(steps)", pairs, target, { $0.depth = steps }, [path]))
            if steps > 1 { rows.append(("chain of \(steps), one less", pairs, target, { $0.depth = steps - 1 }, [])) }
        }
        let start = Int64(p)
        let itself: [(UInt64, UInt64)] = [(p, h), (h, h)]
        let ring: [(UInt64, UInt64)] = [(p, h), (h, h + far), (h + far, h + 2 * far), (h + 2 * far, h)]
        // One more step back from h + far, where four places point near.
        let four: [(UInt64, UInt64)] = [(h + far, h), (p, h + far), (p + 8, h + far), (p + 16, h + far - 8), (p + 24, h + far - 16), (p + 32, h + far - 24)]
        let two: [(UInt64, UInt64)] = [(p, h), (p + 0x1000, p)]
        let system: [(UInt64, UInt64)] = [(a, h), (o, a)]
        let wide: [(UInt64, UInt64)] = [(p, h), (h + 16, h + far), (p + 8, h + far), (p + 16, h + far + 8)]
        let ends: [(UInt64, UInt64)] = [(p, 0), (p + 8, .max - 7), (p + 16, .max)]
        rows += [
            ("points to itself", itself, h + 8, { $0.depth = 10 }, [[start, 8], [start, 0, 8]]),
            ("points to itself, the target", [(p, p)], p, { $0.stopsAtStart = false }, []),
            ("ring of three", ring, h + 8, { $0.depth = 10 }, [[start, 8], [start, 0, 0, 0, 8]]),
            ("three per step", four, h, { _ in }, [[start, 0, 0], [start + 8, 0, 0], [start + 16, 8, 0], [start + 24, 16, 0]]),
            ("two per step", four, h, { $0.offsetsPerStep = 2 }, [[start, 0, 0], [start + 8, 0, 0], [start + 16, 8, 0]]),
            ("all per step", four, h, { $0.offsetsPerStep = nil },
             [[start, 0, 0], [start + 8, 0, 0], [start + 16, 8, 0], [start + 24, 16, 0], [start + 32, 24, 0]]),
            ("not in the first step", four, h + far, { $0.offsetsPerStep = 1 }, [[start, 0], [start + 8, 0], [start + 16, 8], [start + 24, 16], [start + 32, 24]]),
            ("stop at a start", two, h, { _ in }, [[start, 0]]),
            ("go on at a start", two, h, { $0.stopsAtStart = false }, [[start, 0], [start + 0x1000, 0, 0]]),
            ("through Apple's", system, h, { _ in }, [[Int64(o), 0, 0]]),
            ("from Apple's", system, h, { $0.startsInAppleLibraries = true }, [[Int64(a), 0]]),
            ("from none of its own", system, h, { $0.startsInOwnLibraries = false }, []),
            ("last offsets", wide, h + far + 0x5000, { $0.lastOffsets = [16, 0x5000] }, [[start, 16, 0x5000]]),
            ("the last offset, about", wide, h + far + 0x5000, { ($0.lastOffsets, $0.lastOffsetDifference) = ([0x4FF0], 8) }, [[start + 16, 0x4FF8]]),
            ("negative off", wide, h + far - 16, { _ in }, []),
            ("negative on", wide, h + far - 16, { $0.negativeOffsets = true }, [[start + 8, -16], [start, 16, -16], [start + 16, -24]]),
            ("step 8", [(p, h), (p + 8, h + 4), (p + 16, h + 7)], h + 8, { _ in }, [[start, 8]]),
            ("step 4", [(p, h), (p + 8, h + 4), (p + 16, h + 7)], h + 8, { $0.step = 4 }, [[start + 8, 4], [start, 8]]),
            ("step 1", [(p, h), (p + 8, h + 4), (p + 16, h + 7)], h + 8, { $0.step = 1 }, [[start + 16, 1], [start + 8, 4], [start, 8]]),
            ("start in a range", four, h + far, { ($0.lowestStart, $0.highestStart) = (p + 8, p + 16) }, [[start + 8, 0], [start + 16, 8]]),
            ("two values, the lower", [(p, h), (p, h + 8)], h, { _ in }, [[start, 0]]),
            ("two values, the higher", [(p, h), (p, h + far)], h + far, { _ in }, []),
            ("the last address", ends, .max, { ($0.negativeOffsets, $0.step) = (true, 1) }, [[start + 16, 0], [start + 8, 7]]),
            ("the first address", ends, 0, { ($0.negativeOffsets, $0.step) = (true, 1) }, [[start, 0]]),
            ("a known offset before the first address", ends, 0, { $0.lastOffsets = [8] }, []),
            ("a known offset past the last address", ends, .max, { ($0.lastOffsets, $0.lastOffsetDifference) = ([-8], 8) }, [[start + 16, 0]]),
        ]
        for (number, (name, pairs, target, change, wanted)) in rows.enumerated() {
            let map = try SearchRig.map(SearchRig.pairs(pairs), file("built\(number)"))
            let found = try paths(map, to: target, SearchRig.settings(change), name)
            XCTAssertEqual(found.sorted { $0.lexicographicallyPrecedes($1) }, wanted.sorted { $0.lexicographicallyPrecedes($1) }, name)
        }
    }

    func testNearestFirstAndSpotsAreToldBySegment() throws {
        let p = SearchRig.program, h = SearchRig.heap
        let map = try SearchRig.map(SearchRig.pairs([(p, h - 8), (p + 8, h + 8), (p + 0x48, h), (p + 0x50, h - 16), (p + 16, h)]), file(),
                                    names: [.init(row: KeptID(number: 7), name: "Secret gold", address: h)])
        let target = try XCTUnwrap(map.address(ofRow: KeptID(number: 7)))
        XCTAssertNil(map.address(ofRow: KeptID(number: 8)))
        var found: [PointerPath] = []
        _ = try PointerSearch(map, from: .init(address: target), settings: SearchRig.settings { $0.negativeOffsets = true })
            .run { found.append($0); return true }
        XCTAssertTrue(found == [(1, 8, 0), (0, 16, 0), (0, 0, 8), (0, 8, -8), (1, 16, 16)].map {
            PointerPath(start: .init(library: 1, segment: $0.0, offset: $0.1), offsets: [$0.2])
        })
    }

    // MARK: The end of a search

    func testCancelStopAndLimitAtEachPointGiveTheFirstPathsAndTheirReason() throws {
        let map = try SearchRig.map(SearchRig.some(500, seed: 5), file())
        let settings = SearchRig.settings { ($0.depth, $0.stopsAtStart) = (5, false) }
        let search = try PointerSearch(map, from: .init(address: SearchRig.heap + 0x900), settings: settings)
        var all: [PointerPath] = [], looks = 0, seen: [PointerSearchProgress] = []
        let whole = search.run(isCancelled: { looks += 1; return false }, progress: { seen.append($0) }) { all.append($0); return true }
        XCTAssertEqual(whole.end, .done)
        XCTAssertGreaterThan(all.count, 200)
        XCTAssertGreaterThan(looks, 12)
        XCTAssertEqual(whole.progress.branchesDone, whole.progress.branches)
        seen.append(whole.progress)
        for (before, after) in zip(seen, seen.dropFirst()) {
            XCTAssertLessThanOrEqual(before.share, after.share)
            XCTAssertLessThanOrEqual(before.branchesDone, after.branchesDone)
            XCTAssertLessThanOrEqual(before.addresses, after.addresses)
            XCTAssertLessThanOrEqual(before.paths, after.paths)
            XCTAssertLessThanOrEqual(after.questions - before.questions, PointerSearch.patience + 8)
            XCTAssertEqual(before.branches, after.branches)
        }
        XCTAssertGreaterThan(Set(seen.map(\.share)).count, seen.count / 2, "it moves")

        for last in 1...looks {
            var given: [PointerPath] = [], asked = 0
            let outcome = search.run(isCancelled: { asked += 1; return asked == last }) { given.append($0); return true }
            XCTAssertEqual(outcome.end, .cancelled, "look \(last)")
            XCTAssertEqual(asked, last)
            XCTAssertTrue(given == Array(all.prefix(given.count)), "look \(last)")
            XCTAssertLessThanOrEqual(outcome.progress.questions, last * (PointerSearch.patience + 8))
            XCTAssertLessThanOrEqual(outcome.progress.share, 1)
        }
        for most in Array(1...40) + [all.count - 1, all.count] {
            var given: [PointerPath] = []
            let stopped = search.run { given.append($0); return given.count < most }
            XCTAssertEqual(stopped.end, .stopped)
            XCTAssertTrue(given == Array(all.prefix(most)), "stopped at \(most)")
            given = []
            var limited = settings
            limited.mostPaths = most
            let limit = try PointerSearch(map, from: search.branch, settings: limited).run { given.append($0); return true }
            XCTAssertEqual(limit.end, .limit)
            XCTAssertEqual(limit.progress.paths, most)
            XCTAssertTrue(given == Array(all.prefix(most)), "limited to \(most)")
        }
    }

    /// What several workers will need: a branch alone is enough to go on from.
    func testTheBranchesOfTheFirstStepsGiveTheSameTogether() throws {
        let pairs = SearchRig.some(160, seed: 101), map = try SearchRig.map(pairs, file()), target = SearchRig.heap + 0x600
        let settings = SearchRig.settings { ($0.depth, $0.stopsAtStart, $0.lastOffsets, $0.lastOffsetDifference) = (4, false, [8, 0], 128) }
        func run(_ branch: PointerSearchBranch) throws -> [PointerPath] {
            var found: [PointerPath] = []
            XCTAssertEqual(try PointerSearch(map, from: branch, settings: settings).run { found.append($0); return true }.end, .done)
            return found
        }
        var levels = [[PointerSearchBranch(address: target)]]
        for _ in 0..<2 {
            levels.append((levels.last ?? []).flatMap { branch in
                map.pairs(pointingInto: PointerMap.range(around: branch.address, below: 136, above: 128)).compactMap { pair in
                    let offset = Int64(bitPattern: branch.address &- pair.value), known: Int64 = branch.depth == 0 ? 0 : 8
                    let passed = [branch.address] + (map.trail(from: branch.address, offsets: branch.offsets) ?? [])
                    guard offset % 8 == 0, abs(offset - known) <= 128, map.value(at: pair.place) == pair.value,
                          !passed.contains(pair.place) else { return nil }
                    return PointerSearchBranch(address: pair.place, offsets: [offset] + branch.offsets)
                }
            })
        }
        let whole = try run(.init(address: target)), first = try levels[1].flatMap(run)
        XCTAssertGreaterThan(whole.count, 10)
        XCTAssertTrue(Set(first) == Set(whole) && first.count == whole.count, "the first step has no brake, so these are the same")
        // The second step's brake is left out above, so this can only be more.
        var second = try levels[2].flatMap(run)
        for branch in levels[2] {
            if let start = map.spot(of: branch.address), start.library > 0 { second.append(.init(start: start, offsets: branch.offsets)) }
        }
        XCTAssertEqual(Set(second).count, second.count)
        XCTAssertTrue(Set(whole).isSubset(of: second))

        let foreign = [PointerSearchBranch(address: 0x900, offsets: [0]), .init(address: pairs[0].place, offsets: [.min]),
                       .init(address: pairs[0].place, offsets: [.max, 0])]
        for branch in foreign {
            XCTAssertThrowsError(try PointerSearch(map, from: branch)) { XCTAssertEqual($0 as? PointerSearchFault, .foreignBranch) }
        }
        XCTAssertEqual(try PointerSearch(map, from: .init(address: target, offsets: [])).branch.depth, 0)
    }

    func testDamagedPairsNeitherCrashNorHoldASearchUpAndEachPathStillHolds() throws {
        let file = file(), count = Set(SearchRig.some(200, seed: 9)).count
        _ = try SearchRig.map(SearchRig.some(200, seed: 9), file)
        let whole = try [UInt8](Data(contentsOf: file))
        var random = PointerMapSeed(state: 77), found = 0
        for round in 0..<40 {
            var bytes = whole
            for _ in 0..<[1, 20, 400, 3000][round % 4] {
                let word = { 256 + Int(random.next() % UInt64(count * 4)) * 8 }, from = word(), to = word()
                if round % 8 < 4 {
                    for at in 0..<8 { bytes.swapAt(from + at, to + at) }
                } else {
                    for at in 0..<8 { bytes[from + at] = random.next() % 3 == 0 ? UInt8(truncatingIfNeeded: random.next()) : 0xFF }
                }
            }
            try Data(bytes).write(to: file)
            let map = try PointerMap(opening: file)
            for target in [SearchRig.heap + 0x600, 0, .max] {
                let search = try PointerSearch(map, from: .init(address: target), settings: SearchRig.settings {
                    ($0.negativeOffsets, $0.stopsAtStart, $0.step, $0.startsInAppleLibraries) = (true, false, 1, true)
                    ($0.depth, $0.mostPaths) = (10, 3000)
                })
                var looks = 0, wrong = 0
                let outcome = search.run(isCancelled: { looks += 1; return looks > 100 }) { path in
                    let start = map.address(of: path.start)
                    if start.flatMap({ map.trail(from: $0, offsets: path.offsets)?.last }) != target { wrong += 1 }
                    return true
                }
                XCTAssertEqual(wrong, 0, "round \(round)")
                XCTAssertNotEqual(outcome.end, .stopped)
                found += outcome.progress.paths
            }
        }
        XCTAssertGreaterThan(found, 1000)
    }

    // MARK: Settings

    func testSettingsComeBackFieldByFieldAndWrongOnesAreNamed() throws {
        let other = SearchRig.settings {
            ($0.depth, $0.largestOffset, $0.offsetsPerStep, $0.step, $0.stopsAtStart) = (9, 1 << 32, 7, 4, false)
            ($0.startsInProgram, $0.startsInOwnLibraries, $0.startsInAppleLibraries, $0.negativeOffsets) = (false, false, true, true)
            ($0.lastOffsets, $0.lastOffsetDifference) = ([-8, 1 << 32], 12)
            ($0.lowestStart, $0.highestStart, $0.mostPaths) = (1, .max - 1, 42)
        }
        let plain = PointerSearchSettings()
        for (one, two) in zip(Mirror(reflecting: plain).children, Mirror(reflecting: other).children) where one.label != "version" {
            XCTAssertNotEqual("\(one.value)", "\(two.value)", "\(one.label ?? "") is the same in both")
        }
        for settings in [plain, other, SearchRig.settings { $0.offsetsPerStep = nil }] {
            XCTAssertEqual(settings.faults, [])
            let back = try JSONDecoder().decode(PointerSearchSettings.self, from: JSONEncoder().encode(settings))
            XCTAssertTrue(back == settings)
            for (one, two) in zip(Mirror(reflecting: back).children, Mirror(reflecting: settings).children) {
                XCTAssertEqual("\(one.value)", "\(two.value)", one.label ?? "")
            }
        }

        let map = try SearchRig.map([], file())
        let rows: [([PointerSearchFault], (inout PointerSearchSettings) -> Void)] = [
            ([.depth], { $0.depth = 0 }), ([.depth], { $0.depth = 11 }), ([.depth], { $0.depth = .min }),
            ([.largestOffset], { $0.largestOffset = 1 << 32 + 1 }), ([.offsetsPerStep], { $0.offsetsPerStep = 0 }),
            ([.step], { $0.step = 0 }), ([.step], { ($0.step, $0.lastOffsets) = (2, [3]) }),
            ([.noStart], { ($0.startsInProgram, $0.startsInOwnLibraries) = (false, false) }),
            ([.tooManyLastOffsets], { ($0.depth, $0.lastOffsets) = (1, [8, 8]) }),
            ([.lastOffset], { $0.lastOffsets = [.min] }), ([.lastOffsetOffStep], { $0.lastOffsets = [8, 12] }),
            ([.lastOffsetDifference], { $0.lastOffsetDifference = .max }),
            ([.startRange], { ($0.lowestStart, $0.highestStart) = (2, 1) }), ([.mostPaths], { $0.mostPaths = 0 }),
            ([.depth, .step, .mostPaths], { ($0.depth, $0.step, $0.mostPaths) = (-1, -8, -1) }),
        ]
        for (faults, change) in rows {
            let settings = SearchRig.settings(change)
            XCTAssertEqual(settings.faults, faults)
            XCTAssertThrowsError(try PointerSearch(map, from: .init(address: 0), settings: settings)) {
                XCTAssertEqual($0 as? PointerSearchFault, faults.first)
            }
        }

        let text = String(decoding: try JSONEncoder().encode(plain), as: UTF8.self)
        for (old, new, fault) in [("\"version\":1", "\"version\":2", .newer), ("\"version\":1", "\"version\":0", .unreadable),
                                  ("\"depth\":5", "\"depth\":\"Secret\"", .unreadable), ("\"depth\":5", "\"depth\":99999999999999999999", .unreadable),
                                  ("\"depth\":5", "\"other\":5", .unreadable), ("{", "[", .unreadable)] as [(String, String, PointerSearchFault)] {
            XCTAssertTrue(text.contains(old), old)
            let changed = Data(text.replacingOccurrences(of: old, with: new).utf8)
            XCTAssertThrowsError(try JSONDecoder().decode(PointerSearchSettings.self, from: changed)) {
                if new != "[" { XCTAssertEqual($0 as? PointerSearchFault, fault, new) }
            }
        }
        let words = PointerSearchFault.allCases.map(PointerSearchWords.fault)
        XCTAssertEqual(Set(words).count, words.count)
        for text in words {
            XCTAssertTrue(text.hasSuffix(".") && text.count < 70, text)
            XCTAssertNil(text.firstMatch(of: /[\d\/]/), text)
        }
    }

    // MARK: Measured, not judged

    func testHowMuchAMillionPairsAskFor() throws {
        guard ProcessInfo.processInfo.environment["PROSPER_HEAVY_TESTS"] == "1" else { throw XCTSkip("heavy only") }
        let (map, targets) = try SearchRig.million(file()), clock = ContinuousClock()
        for (number, target) in targets.enumerated() {
            let search = try PointerSearch(map, from: .init(address: target))
            var sum = 0, outcome: PointerSearchOutcome?
            let time = clock.measure { outcome = search.run { sum &+= $0.offsets.count; return true } }
            let progress = try XCTUnwrap(outcome).progress
            print("SEARCH \(map.count) pairs, target \(number): \(progress.questions) questions, \(progress.addresses) addresses, "
                + "\(progress.paths) paths, \(time)")
        }
    }
}
