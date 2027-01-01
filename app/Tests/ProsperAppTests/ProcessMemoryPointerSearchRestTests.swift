import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3627: a search that was stopped goes on later. The law: all pieces together give what one whole search gives, none twice.
///
/// No row waits for a time to pass or counts on who is faster; a minute in here only ends a row that would hang otherwise.
final class ProcessMemoryPointerSearchRestTests: XCTestCase {
    private typealias Rest = PointerSearchRest
    private lazy var folder = tempDir("rest")

    private func map(_ pairs: [PointerPair], _ name: String) throws -> PointerMap {
        try SearchRig.map(pairs, folder.appendingPathComponent("maps/\(name).map"))
    }

    private func alone(_ search: PointerSearch) -> (paths: [PointerPath], outcome: PointerSearchOutcome) {
        var paths: [PointerPath] = []
        let outcome = search.run { paths.append($0); return true }
        return (paths, outcome)
    }

    private func wait(line: UInt = #line, until isThere: () -> Bool) {
        let end = ContinuousClock.now.advanced(by: .seconds(60))
        while !isThere() {
            guard ContinuousClock.now < end else { return XCTFail("never came", line: line) }
            usleep(200)
        }
    }

    /// As it comes out of its file.
    private func read(_ rest: Rest) throws -> Rest { try rest.encoded().withUnsafeBytes { try Rest(reading: $0) } }

    private func refusal(_ rest: Rest, _ search: PointerSearch) -> PointerSearchRestFault? {
        do {
            _ = try PointerSearchCrew(search, from: rest, workers: 1)
            return nil
        } catch { return error }
    }

    private func some(_ seed: UInt64, _ name: String, _ change: (inout PointerSearchSettings) -> Void = { _ in }) throws -> PointerSearch {
        try PointerSearch(try map(SearchRig.some(500, seed: seed), name), from: .init(address: SearchRig.heap + 0x900),
                          settings: SearchRig.settings { $0.stopsAtStart = false; change(&$0) })
    }

    // MARK: The law

    /// One run after the other without a crew, each from the steps the one before has left: the same paths in the same order,
    /// and no question asked twice.
    func testStepsThatWereLeftGiveTheOtherPaths() throws {
        var random = PointerMapSeed(state: 3627), atPaths = 0, atLooks = 0
        for seed in 0..<3 as Range<UInt64> {
            let pairs = SearchRig.some(160, seed: 100 + seed), map = try map(pairs, "steps\(seed)")
            for (at, target) in SearchRig.targets(pairs, seed: seed).enumerated() {
                for (name, change) in SearchRig.rows() {
                    var settings = SearchRig.near
                    change(&settings)
                    let search = try PointerSearch(map, from: .init(address: target), settings: settings), one = alone(search)
                    for round in 0..<3 {
                        let what = "map \(seed), target \(at), \(name), round \(round)"
                        var paths: [PointerPath] = [], steps: [Rest.Step] = [], questions = 0, addresses = 0, share = 0.0, pieces = 0
                        while true {
                            // In the first round at each path, in the others after some looks; the 20th piece goes to the end.
                            pieces += 1
                            var looks = round == 0 || pieces == 20 ? Int.max : Int(random.next() % 40), left: [Rest.Step]?
                            let outcome = search.run(from: steps, patience: 1, isCancelled: { looks -= 1; return looks < 0 }, progress: {
                                if $0.share < share { XCTFail("\(what): the share goes back") }
                            }, handsOut: { _, _ in false }, left: { left = $0 }) { paths.append($0); return round > 0 || pieces >= 20 }
                            questions += outcome.progress.questions
                            addresses += outcome.progress.addresses
                            XCTAssertGreaterThanOrEqual(outcome.progress.share, share, what)
                            share = outcome.progress.share
                            XCTAssertEqual(left == nil, outcome.end == .done, what)
                            guard let left else { break }
                            XCTAssertLessThanOrEqual(left.count, settings.depth, what)
                            if outcome.end == .stopped { atPaths += 1 } else { atLooks += 1 }
                            steps = left
                        }
                        XCTAssertTrue(paths == one.paths, "\(what): other paths, or in another order")
                        XCTAssertEqual(questions, one.outcome.progress.questions, what)
                        XCTAssertEqual(addresses, one.outcome.progress.addresses, what)
                    }
                }
            }
        }
        XCTAssertGreaterThan(atPaths, 1000)
        XCTAssertGreaterThan(atLooks, 1000)
    }

    private final class Canceller: @unchecked Sendable {
        private let lock = NSLock()
        private var left: Int
        weak var crew: PointerSearchCrew?
        init(after left: Int) { self.left = left }
        func count() {
            let isNow = lock.withLock { left -= 1; return left == 0 }
            if isNow { crew?.cancel() }
        }
    }

    /// Three stops at any place, each piece with another number of workers, each rest through its file's bytes.
    private func checkPieces(_ search: PointerSearch, _ what: String, _ random: inout PointerMapSeed, _ stops: inout [String: Int]) throws {
        let one = alone(search)
        var paths: [PointerPath] = [], rest: Rest?, number = 0, seen = PointerSearchCrewProgress()
        while true {
            number += 1
            let workers = [1, 2, 3, 8][Int(random.next() % 4)], kind = number > 3 ? "none" : ["before", "arrives", "path", "look"][Int(random.next() % 4)]
            let canceller = Canceller(after: 1 + Int(random.next() % 12)), last = 1 + Int(random.next() % 12)
            let limits = PointerSearchCrew.Limits(
                queue: [0, 1, 64][Int(random.next() % 3)], piece: [1, 3, 256][Int(random.next() % 3)], pieces: [1, 16][Int(random.next() % 2)],
                pace: .zero, patience: [1, 20, 2048][Int(random.next() % 3)], arrives: { if kind == "arrives" { canceller.count() } })
            let crew = try rest.map { try PointerSearchCrew(search, from: try read($0), workers: workers, limits: limits) }
                ?? PointerSearchCrew(search, workers: workers, limits: limits)
            canceller.crew = crew
            XCTAssertTrue(crew.rest == nil, what)
            if kind == "before" { crew.cancel() }
            var pieces = 0
            let outcome = try crew.run(progress: {
                XCTAssertTrue($0.share >= seen.share && $0.questions >= seen.questions && $0.paths >= seen.paths, "\(what): a number goes back")
                seen = $0
                if kind == "look" { canceller.count() }
            }) {
                paths += $0
                pieces += 1
                if kind == "path", pieces == last { crew.cancel() }
                return true
            }
            XCTAssertEqual(outcome.progress.paths, paths.count, what)
            XCTAssertGreaterThanOrEqual(outcome.progress.share, seen.share, what)
            seen = outcome.progress
            rest = crew.rest
            XCTAssertEqual(rest == nil, outcome.end == .done, what)
            guard let rest, number < 9 else { break }
            XCTAssertEqual(outcome.end, .cancelled, what)
            XCTAssertEqual(rest.progress, outcome.progress, what)
            XCTAssertLessThanOrEqual(rest.parts.count, Rest.mostParts, what)
            stops[kind, default: 0] += 1
        }
        XCTAssertEqual(paths.count, one.paths.count, what)
        XCTAssertTrue(Set(paths).count == paths.count && Set(paths) == Set(one.paths), "\(what): other paths")
        XCTAssertEqual(seen.questions, one.outcome.progress.questions, what)
        XCTAssertEqual(seen.addresses, one.outcome.progress.addresses, what)
        XCTAssertEqual(seen.thrownAway, one.outcome.progress.thrownAway, what)
        XCTAssertEqual(seen.share, 1, what)
    }

    func testAllPiecesTogetherGiveTheWholeSearch() throws {
        var random = PointerMapSeed(state: 27), stops: [String: Int] = [:], thrownAway = 0
        for seed in 0..<3 as Range<UInt64> {
            let pairs = SearchRig.some(160, seed: 100 + seed), searched = try map(pairs, "law\(seed)")
            // Another start of the program in which some pointers are not there.
            let other = try map(pairs.enumerated().filter { $0.offset % 9 != 0 }.map(\.element), "other\(seed)")
            for (at, target) in SearchRig.targets(pairs, seed: seed).enumerated() {
                let comparison = try? PointerComparison(searched, with: [PointerCompareMap(other, address: target)])
                for (name, change) in SearchRig.rows() {
                    var settings = SearchRig.near
                    change(&settings)
                    let what = "map \(seed), target \(at), \(name)", branch = PointerSearchBranch(address: target)
                    for _ in 0..<2 {
                        try checkPieces(try PointerSearch(searched, from: branch, settings: settings), what, &random, &stops)
                    }
                    guard let comparison else { continue }
                    let search = try PointerSearch(comparison, from: branch, settings: settings)
                    thrownAway += alone(search).outcome.progress.thrownAway.reduce(0, +)
                    try checkPieces(search, "\(what), compared", &random, &stops)
                }
            }
        }
        print("REST stops: \(stops)")
        XCTAssertGreaterThan(thrownAway, 100)
        for kind in ["before", "arrives", "path", "look"] { XCTAssertGreaterThan(stops[kind, default: 0], 50, kind) }
    }

    /// The one worker stands with a path in his hand when the cancel comes, and has not gone on behind its place.
    func testACancelAtAPathLosesNothingBehindIt() throws {
        let search = try some(5, "path"), one = alone(search)
        XCTAssertGreaterThan(one.paths.count, 200)
        for last in stride(from: 1, through: 60, by: 4) {
            let limits = PointerSearchCrew.Limits(piece: 1, pieces: 1, patience: 1 << 40)
            let crew = PointerSearchCrew(search, workers: 1, limits: limits)
            var paths: [PointerPath] = []
            XCTAssertEqual(try crew.run { paths += $0; if paths.count == last { crew.cancel() }; return true }.end, .cancelled)
            let next = try PointerSearchCrew(search, from: try XCTUnwrap(crew.rest), workers: 1)
            XCTAssertEqual(try next.run { paths += $0; return true }.end, .done)
            XCTAssertTrue(paths == one.paths, "stopped at path \(last)")
        }
    }

    /// Holds all workers but the first back until the crew is cancelled.
    private final class Door: @unchecked Sendable {
        private let gate = NSCondition()
        private var isOpen = false, first: ObjectIdentifier?
        func arrive() {
            gate.withLock {
                let me = ObjectIdentifier(Thread.current)
                if first == nil { first = me }
                let end = Date(timeIntervalSinceNow: 60)
                while first != me, !isOpen { guard gate.wait(until: end) else { return } }
            }
        }
        func open() { gate.withLock { isOpen = true; gate.broadcast() } }
    }

    /// What waits in the queue belongs to the rest once, and not to the one who gave it away too.
    func testBranchesThatWaitAreInTheRestOnce() throws {
        let fans = [30, 3, 3, 3]
        let search = try PointerSearch(try map(SearchRig.tree(fans), "queue"), from: .init(address: SearchRig.heap + 8),
                                       settings: SearchRig.settings { $0.depth = 4 })
        for queue in [1, 3, 64] {
            let door = Door(), waiting = min(queue, 7)
            let crew = PointerSearchCrew(search, workers: 8, limits: .init(queue: queue, piece: 1, pieces: 1, arrives: { door.arrive() }))
            var paths: [PointerPath] = []
            let outcome = try crew.run {
                paths += $0
                if paths.count == 1 {
                    XCTAssertEqual(crew.seen.handedOut, waiting)
                    crew.cancel()
                    door.open()
                }
                return true
            }
            XCTAssertEqual(outcome.end, .cancelled)
            let rest = try XCTUnwrap(crew.rest)
            XCTAssertEqual(rest.parts.count, waiting + 1)
            XCTAssertEqual(rest.parts.count { $0.steps.isEmpty }, waiting)
            // Nobody has begun: the same is left again, as often as one likes.
            var again = rest
            for _ in 0..<3 {
                let idle = try PointerSearchCrew(search, from: again)
                idle.cancel()
                XCTAssertEqual(try idle.run { _ in XCTFail("a path"); return true }.progress, rest.progress)
                again = try XCTUnwrap(idle.rest)
                XCTAssertEqual(again, rest)
            }
            _ = try PointerSearchCrew(search, from: again, workers: 5).run { paths += $0; return true }
            XCTAssertEqual(paths.count, 810)
            XCTAssertEqual(Set(paths).count, 810)
        }
    }

    /// One worker has to wait in the middle of his branch when the cancel comes.
    func testAWorkerThatWaitsForItsTurnKeepsItsBranch() throws {
        let search = try PointerSearch(try map(SearchRig.tree([2, 8, 8, 8, 8]), "turn"), from: .init(address: SearchRig.heap + 8),
                                       settings: SearchRig.settings { $0.depth = 5 })
        let crew = PointerSearchCrew(search, workers: 2, limits: .init(piece: 1, pieces: 1, patience: 50))
        var paths: [PointerPath] = [], hasWaited = false
        let outcome = try crew.run {
            paths += $0
            if paths.count == 1 {
                self.wait { crew.progress.working == 2 }
                crew.workers = 1
            }
            // Each branch has 4096 paths, so the other one has not ended and this one still waits.
            if !hasWaited, crew.seen.pauses == 1 {
                hasWaited = true
                XCTAssertLessThan(paths.count, 4096)
                crew.cancel()
            }
            return true
        }
        XCTAssertEqual(outcome.end, .cancelled)
        XCTAssertGreaterThan(try XCTUnwrap(crew.rest).parts.count, 1, "the branch of each")
        _ = try PointerSearchCrew(search, from: try XCTUnwrap(crew.rest), workers: 3).run { paths += $0; return true }
        XCTAssertEqual(paths.count, 8192)
        XCTAssertEqual(Set(paths).count, 8192)
    }

    func testOnlyACancelLeavesARestAndTheMostPathsHoldForAllPieces() throws {
        let search = try some(5, "ends") { $0.mostPaths = 50 }, limits = PointerSearchCrew.Limits(piece: 1, pieces: 1)
        let refused = PointerSearchCrew(search, workers: 3, limits: limits)
        XCTAssertEqual(try refused.run { _ in refused.cancel(); return false }.end, .stopped)
        XCTAssertTrue(refused.rest == nil)
        let full = PointerSearchCrew(search, workers: 3, limits: limits)
        XCTAssertEqual(try full.run { _ in true }.end, .limit)
        XCTAssertTrue(full.rest == nil)

        let first = PointerSearchCrew(search, workers: 3, limits: limits)
        var paths: [PointerPath] = []
        _ = try first.run { paths += $0; if paths.count == 20 { first.cancel() }; return true }
        XCTAssertLessThan(paths.count, 50)
        let second = try PointerSearchCrew(search, from: try XCTUnwrap(first.rest), workers: 3, limits: limits)
        let outcome = try second.run { paths += $0; return true }
        XCTAssertEqual(outcome.end, .limit)
        XCTAssertEqual(outcome.progress.paths, 50)
        XCTAssertEqual(Set(paths).count, 50)
        XCTAssertTrue(second.rest == nil)
    }

    // MARK: Who it belongs to

    /// Cancelled at the 30th path by one worker.
    private func stopped(_ search: PointerSearch) throws -> Rest {
        let crew = PointerSearchCrew(search, workers: 1, limits: .init(piece: 1, pieces: 1))
        var count = 0
        _ = try crew.run { count += $0.count; if count == 30 { crew.cancel() }; return true }
        return try XCTUnwrap(crew.rest)
    }

    func testAnotherMapAddressOrOtherSettingsAreRefused() throws {
        let search = try some(5, "one"), rest = try read(stopped(search)), map = search.map, branch = search.branch
        XCTAssertNil(refusal(rest, search))
        // The same file opened again is the same map.
        let copy = try PointerMap(opening: folder.appendingPathComponent("maps/one.map"))
        XCTAssertNil(refusal(rest, try PointerSearch(copy, from: branch, settings: search.settings)))

        let pairs = SearchRig.some(500, seed: 5), other = try self.map(Array(pairs.dropLast()), "two")
        XCTAssertEqual(refusal(rest, try PointerSearch(other, from: branch, settings: search.settings)), .otherMap)
        XCTAssertEqual(refusal(rest, try PointerSearch(map, from: .init(address: branch.address + 8), settings: search.settings)), .otherAddress)
        var settings = search.settings
        settings.offsetsPerStep = 4
        XCTAssertEqual(refusal(rest, try PointerSearch(map, from: branch, settings: settings)), .otherSettings)

        // The maps it was compared with, the address there and their order belong to it.
        let third = try self.map(Array(pairs.dropLast(2)), "three"), address = branch.address
        func compared(_ maps: [PointerMap], _ address: UInt64) throws -> PointerSearch {
            try PointerSearch(try PointerComparison(map, with: maps.map { PointerCompareMap($0, address: address) }), from: branch,
                              settings: search.settings)
        }
        let both = try compared([other, third], address), bothRest = try read(stopped(both))
        XCTAssertNil(refusal(bothRest, both))
        XCTAssertEqual(refusal(rest, both), .otherMap)
        for wrong in [search, try compared([other], address), try compared([third, other], address), try compared([other, third], address + 8)] {
            XCTAssertEqual(refusal(bothRest, wrong), .otherMap)
        }
    }

    /// Whoever writes the file can make its sum right, so each number is looked up in the map.
    func testARestNoSearchHasLeftIsRefused() throws {
        let search = try some(5, "forged"), rest = try stopped(search)
        let part = try XCTUnwrap(rest.parts.first), steps = part.steps
        XCTAssertGreaterThan(steps.count, 1)
        let first = try XCTUnwrap(steps.first), last = try XCTUnwrap(steps.last), lastHit = try XCTUnwrap(first.lastHit)
        func step(_ s: Rest.Step, address: UInt64? = nil, offset: Int64? = nil, lower: Int? = nil, upper: Int? = nil, hits: Int? = nil,
                  lastHit: Int64?? = nil) -> Rest.Step {
            .init(address: address ?? s.address, offset: offset ?? s.offset, lower: lower ?? s.lower, upper: upper ?? s.upper,
                  hits: hits ?? s.hits, lastHit: lastHit ?? s.lastHit)
        }
        func with(_ parts: [Rest.Part], _ progress: PointerSearchCrewProgress? = nil) -> PointerSearchRestFault? {
            refusal(Rest(search, progress: progress ?? rest.progress, parts: parts), search)
        }
        func with(first changed: Rest.Step) -> PointerSearchRestFault? {
            with([.init(branch: part.branch, part: part.part, steps: [changed] + steps.dropFirst())])
        }
        func with(last changed: Rest.Step) -> PointerSearchRestFault? {
            with([.init(branch: part.branch, part: part.part, steps: steps.dropLast() + [changed])])
        }
        XCTAssertNil(with(rest.parts))
        let whole = search.opened([step(first, lower: 1 << 40, upper: 0, hits: 0, lastHit: .some(nil))]).open.first?.count ?? 0
        XCTAssertEqual(with(first: step(first, lower: whole + 1)), .damaged, "one more than there are")
        XCTAssertEqual(with(first: step(first, lower: -1)), .damaged)
        XCTAssertEqual(with(first: step(first, upper: 1)), .damaged, "a side this step does not have")
        XCTAssertEqual(with(first: step(first, address: first.address + 8)), .damaged)
        XCTAssertEqual(with(first: step(first, offset: 8)), .damaged)
        XCTAssertEqual(with(first: step(first, hits: whole + 1)), .damaged)
        XCTAssertEqual(with(first: step(first, hits: 0)), .damaged, "a last hit and no hit")
        for offset in [lastHit + 1, lastHit + 8, -8, 4096, .max, .min] {
            XCTAssertEqual(with(first: step(first, lastHit: offset)), .damaged, "\(offset)")
        }
        XCTAssertEqual(with(last: step(last, address: 8)), .damaged, "nothing is held there")
        XCTAssertEqual(with(last: step(last, hits: 4)), .damaged, "more than the settings allow")
        XCTAssertEqual(with([.init(branch: part.branch, part: 1, steps: Array(repeating: first, count: 6))]), .damaged, "too deep")
        XCTAssertEqual(with([.init(branch: part.branch, part: 1, steps: [first, first])]), .damaged, "a place twice")
        XCTAssertEqual(with([part, part]), .damaged, "a branch twice")
        XCTAssertEqual(with([]), .damaged)

        // A branch of its own: the place of the second step, reached as the first one has come to it.
        let inner = steps[1], branch = PointerSearchBranch(address: inner.address, offsets: [inner.offset])
        func with(_ branch: PointerSearchBranch) -> PointerSearchRestFault? { with([.init(branch: branch, part: 0, steps: [])]) }
        XCTAssertNil(with(branch))
        for wrong in [PointerSearchBranch(address: inner.address, offsets: [inner.offset + 8]), .init(address: inner.address),
                      .init(address: inner.address, offsets: [inner.offset, 0]), .init(address: 8, offsets: [0]),
                      .init(address: inner.address, offsets: Array(repeating: inner.offset, count: 5))] {
            XCTAssertEqual(with(wrong), .damaged)
        }

        var progress = rest.progress
        progress.paths = search.settings.mostPaths
        XCTAssertEqual(with(rest.parts, progress), .damaged)
        progress = rest.progress
        progress.thrownAway = [0]
        XCTAssertEqual(with(rest.parts, progress), .damaged)
    }

    /// A branch that leads to the address in the map, by an offset these settings do not take.
    func testOffsetsOutsideTheSettingsAreRefused() throws {
        let p = SearchRig.program, h = SearchRig.heap
        let map = try map(SearchRig.pairs([(h + 0x1000, h), (p, h + 0x1000)]), "offsets")
        func with(_ target: UInt64, _ offset: Int64, _ change: (inout PointerSearchSettings) -> Void) throws -> PointerSearchRestFault? {
            let search = try PointerSearch(map, from: .init(address: target), settings: SearchRig.settings(change))
            return refusal(Rest(search, progress: .init(), parts: [
                .init(branch: .init(address: h + 0x1000, offsets: [offset]), part: 1, steps: [])]), search)
        }
        for (offset, known, difference, negative, wanted) in [
            (64, [], 0, false, nil), (72, [], 0, false, .damaged), (60, [], 0, false, .damaged), (-8, [], 0, false, .damaged),
            (-64, [], 0, true, nil), (-72, [], 0, true, .damaged), (128, [128], 0, false, nil), (136, [128], 0, false, .damaged),
            (136, [128], 8, false, nil), (120, [128], 8, false, nil), (112, [128], 8, false, .damaged),
        ] as [(Int64, [Int64], UInt64, Bool, PointerSearchRestFault?)] {
            XCTAssertEqual(try with(UInt64(Int64(h) + offset), offset) {
                ($0.largestOffset, $0.lastOffsets, $0.lastOffsetDifference, $0.negativeOffsets) = (64, known, difference, negative)
            }, wanted, "\(offset), \(known), \(difference)")
        }
    }

    // MARK: The file

    private var file: URL { folder.appendingPathComponent("rests/a.rest") }

    func testTheFileIsWholeOrNotThere() throws {
        let search = try some(5, "file"), rest = try stopped(search)
        try rest.write(to: file)
        XCTAssertEqual(try Rest(opening: file), rest)
        XCTAssertEqual(try PointerMapRig.inFolder(file), ["a.rest"])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertLessThan(try Data(contentsOf: file).count, 4096)

        // Each call of the system fails once: what was there stays, and nothing else.
        let other = Rest(search, progress: rest.progress, parts: [.init(branch: search.branch, part: 1, steps: [])])
        let counted = PointerMapSteps()
        try other.write(to: folder.appendingPathComponent("rests/b.rest"), calls: counted.calls)
        XCTAssertEqual(try PointerMapRig.inFolder(file), ["a.rest", "b.rest"])
        XCTAssertTrue(counted.all.contains(.write) && counted.all.contains(.sync) && counted.all.contains(.rename))
        for (at, kind) in counted.all.enumerated() {
            for code in [EIO, ENOSPC] {
                let steps = PointerMapSteps()
                steps.at(at, code: code)
                let fault = PointerMapRig.fault { try other.write(to: file, calls: steps.calls) }
                // Without a clone the bytes are copied.
                if kind != .clone {
                    XCTAssertEqual(fault, code == ENOSPC ? .diskFull : .cannotWrite, "\(kind)")
                    XCTAssertEqual(try Rest(opening: file), rest, "\(kind)")
                } else {
                    XCTAssertNil(fault)
                    try rest.write(to: file)
                }
                XCTAssertEqual(try PointerMapRig.inFolder(file), ["a.rest", "b.rest"], "\(kind)")
            }
        }
        XCTAssertEqual(PointerMapRig.fault { _ = try Rest(opening: folder.appendingPathComponent("rests/none")) }, .missing)
        XCTAssertEqual(PointerMapRig.fault { _ = try Rest(opening: folder.appendingPathComponent("maps/file.map")) }, .notAMap)

        // The largest one there can be fits.
        let steps = Array(repeating: Rest.Step(address: .max, offset: .min, lower: 1 << 56, upper: 1 << 56, hits: 1 << 56, lastHit: .max), count: 10)
        let parts = (0..<Rest.mostParts).map {
            Rest.Part(branch: .init(address: UInt64($0), offsets: Array(repeating: .max, count: 10)), part: 1, steps: steps)
        }
        let largest = Rest(search, progress: rest.progress, parts: parts)
        XCTAssertEqual(try read(largest), largest)
        XCTAssertEqual(PointerMapRig.fault { _ = try Rest(search, progress: rest.progress, parts: parts + [parts[0]]).encoded() }, .notWhole)
    }

    private func put(_ number: UInt64, _ at: Int, _ bytes: inout [UInt8]) {
        withUnsafeBytes(of: number.littleEndian) { bytes.replaceSubrange(at..<at + 8, with: $0) }
    }

    /// Both sums made right again, as somebody else's program could.
    private func mended(_ bytes: [UInt8]) -> [UInt8] {
        var bytes = bytes
        put(bytes[256...].withUnsafeBytes(PointerMapHead.sum), 40, &bytes)
        put(bytes[..<248].withUnsafeBytes(PointerMapHead.sum), 248, &bytes)
        return bytes
    }

    private func fault(_ bytes: [UInt8]) -> PointerMapFault? {
        PointerMapRig.fault { _ = try bytes.withUnsafeBytes { try Rest(reading: $0) } }
    }

    func testADamagedFileIsRefusedOrGivesRightPathsOnly() throws {
        let search = try some(5, "damage"), rest = try stopped(search), good = try rest.encoded(), all = Set(alone(search).paths)
        XCTAssertEqual(mended(good), good, "the sums are where these rows take them to be")
        XCTAssertNil(fault(good))
        for at in good.indices {
            var bytes = good
            bytes[at] ^= 1
            XCTAssertEqual(fault(bytes), at < 12 ? .notAMap : (13..<16).contains(at) ? .newer : .damaged, "byte \(at)")
        }
        var newer = good
        newer[12] = 2
        XCTAssertEqual(fault(mended(newer)), .newer)
        for length in [0, 7] { XCTAssertEqual(fault(Array(good[..<length])), .notAMap) }
        for length in [8, 255, 256, 257, good.count - 1] { XCTAssertEqual(fault(Array(good[..<length])), .damaged) }
        XCTAssertEqual(fault(mended(good + [0])), .damaged)

        // Each number at its worst, the sums right. What is taken gives no path the whole search would not take for right.
        var taken = 0, refused = 0
        let settingsEnd = 256 + Int(good[16]) + Int(good[17]) << 8
        func look(_ bytes: [UInt8], _ what: String) throws {
            let bytes = mended(bytes)
            guard fault(bytes) == nil else { return refused += 1 }
            let changed = try bytes.withUnsafeBytes { try Rest(reading: $0) }
            guard let crew = try? PointerSearchCrew(search, from: changed, workers: 1, limits: .init(piece: 16)) else { return refused += 1 }
            taken += 1
            var paths: [PointerPath] = []
            _ = try crew.run { paths += $0; return paths.count < 2000 }
            for path in paths where !all.contains(path) {
                XCTAssertEqual(search.map.address(of: path.start).flatMap { search.map.trail(from: $0, offsets: path.offsets)?.last },
                               search.branch.address, what)
                XCTAssertLessThanOrEqual(path.offsets.count, search.settings.depth, what)
            }
        }
        for at in Array(stride(from: 16, to: 56, by: 8)) + Array(stride(from: settingsEnd, to: good.count, by: 8)) {
            let old = good[at..<at + 8].reversed().reduce(0) { $0 << 8 | UInt64($1) }
            for number in [0, 1, old &- 1, old &+ 1, old &+ 8, 11, 129, 1 << 56, 1 << 56 + 1, 1 << 63, .max] as [UInt64] where number != old {
                var bytes = good
                put(number, at, &bytes)
                try look(bytes, "\(number) at \(at)")
            }
        }
        var random = PointerMapSeed(state: 36)
        for round in 0..<300 {
            var bytes = good
            let from = [256, settingsEnd, settingsEnd + Int(random.next() % UInt64(good.count - settingsEnd))][round % 3]
            for at in from..<min(good.count, round % 3 == 2 ? from + 12 : good.count) { bytes[at] = UInt8(truncatingIfNeeded: random.next()) }
            try look(bytes, "round \(round)")
        }
        XCTAssertGreaterThan(taken, 10)
        XCTAssertGreaterThan(refused, 300)
    }

    func testEachCountHasItsLimit() throws {
        let search = try some(5, "limits"), good = try stopped(search).encoded()
        let numbers = 256 + Int(good[16]) + Int(good[17]) << 8, beginning = numbers + 4 * 8 + 7 * 8
        // Maps and branches in the head, what was counted, the share, the offsets of the beginning, of a branch and its steps.
        for (at, number) in [(16, 1 << 16 + 1), (24, 17), (32, 0), (32, 129), (numbers, 1 << 56 + 1), (numbers + 8, .max), (numbers + 16, 1 << 63),
                             (numbers + 24, Double.nan.bitPattern), (numbers + 24, 1.5.bitPattern), (numbers + 24, (-0.5).bitPattern),
                             (beginning + 8, 11), (beginning + 16, Double.infinity.bitPattern), (beginning + 32, .max),
                             (beginning + 40, 11)] as [(Int, UInt64)] {
            var bytes = good
            put(number, at, &bytes)
            XCTAssertEqual(fault(mended(bytes)), .damaged, "\(number) at \(at)")
        }
    }

    func testWhatAPersonReads() {
        let words = PointerSearchRestFault.allCases.map { PointerSearchRestWords.fault($0) } + PointerMapFault.allCases.map { PointerSearchRestWords.fault($0) }
        for text in words {
            XCTAssertTrue(text.hasSuffix(".") && text.count < 75, text)
            XCTAssertNil(text.firstMatch(of: /[\d\/]/), text)
        }
    }
}
