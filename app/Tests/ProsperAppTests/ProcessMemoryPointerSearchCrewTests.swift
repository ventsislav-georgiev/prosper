import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3194: several workers on one search. What one worker finds (#3187) is what is right.
///
/// No row waits for a time to pass or counts on who is faster: where a row needs workers to be at a certain point it holds
/// them there. A minute in here only ends a row that would hang otherwise.
final class ProcessMemoryPointerSearchCrewTests: XCTestCase {
    private func file(_ label: String = #function) -> URL { tempDir(label).appendingPathComponent("maps/a.map") }

    private struct Got {
        var pieces: [[PointerPath]] = []
        let outcome: PointerSearchCrewOutcome
        var paths: [PointerPath] { pieces.flatMap { $0 } }
    }

    private func crew(_ search: PointerSearch, _ workers: Int, queue: Int = 64, piece: Int = 1, pieces: Int = 1,
                      pace: Duration = .milliseconds(1), arrives: @escaping @Sendable () -> Void = {}) -> PointerSearchCrew {
        PointerSearchCrew(search, workers: workers,
                          limits: .init(queue: queue, piece: piece, pieces: pieces, pace: pace, arrives: arrives))
    }

    /// Runs it and checks what holds for every run, however it ends. `each` gets the number of the piece, from 1.
    private func run(_ crew: PointerSearchCrew, _ what: String = "", line: UInt = #line, each: (Int) -> Bool = { _ in true },
                     progress: (PointerSearchCrewProgress) -> Void = { _ in }) throws -> Got {
        let caller = Thread.current
        var pieces: [[PointerPath]] = [], isIn = false, isOver = false, seen: [PointerSearchCrewProgress] = []
        let outcome = try crew.run(progress: {
            XCTAssertTrue(Thread.current === caller && !isIn, what, line: line)
            seen.append($0)
            progress($0)
        }) { paths in
            XCTAssertTrue(Thread.current === caller, what, line: line)
            XCTAssertFalse(isIn, "\(what): two at once", line: line)
            XCTAssertFalse(isOver, "\(what): a piece after the end", line: line)
            XCTAssertFalse(paths.isEmpty, what, line: line)
            isIn = true
            defer { isIn = false }
            pieces.append(paths)
            isOver = !each(pieces.count)
            return !isOver
        }
        XCTAssertEqual(crew.seen.threads, 0, "\(what): threads that have not ended", line: line)
        XCTAssertEqual(outcome.progress.working, 0, what, line: line)
        XCTAssertEqual(outcome.progress, crew.progress, "\(what): somebody works on", line: line)
        XCTAssertFalse(seen.isEmpty, what, line: line)
        seen.append(outcome.progress)
        for (before, after) in zip(seen, seen.dropFirst()) where before.addresses > after.addresses || before.paths > after.paths
            || before.questions > after.questions || before.share > after.share || !(0...1).contains(after.share) {
            XCTFail("\(what): progress goes back", line: line)
        }
        let got = Got(pieces: pieces, outcome: outcome), all = got.paths
        XCTAssertEqual(outcome.progress.paths, all.count, what, line: line)
        return got
    }

    private func alone(_ search: PointerSearch) -> (paths: [PointerPath], outcome: PointerSearchOutcome) {
        var paths: [PointerPath] = []
        let outcome = search.run { paths.append($0); return true }
        return (paths, outcome)
    }

    /// All of it: the same paths, none twice, the same work, the same end.
    private func check(_ got: Got, _ one: (paths: [PointerPath], outcome: PointerSearchOutcome), _ what: String, line: UInt = #line) {
        let paths = got.paths
        XCTAssertEqual(paths.count, one.paths.count, what, line: line)
        XCTAssertTrue(Set(paths) == Set(one.paths), "\(what): other paths", line: line)
        XCTAssertEqual(got.outcome.end, one.outcome.end, what, line: line)
        XCTAssertEqual(got.outcome.progress.questions, one.outcome.progress.questions, what, line: line)
        XCTAssertEqual(got.outcome.progress.addresses, one.outcome.progress.addresses, what, line: line)
        XCTAssertEqual(got.outcome.progress.share, 1, what, line: line)
        XCTAssertEqual(got.outcome.notGiven, 0, what, line: line)
    }

    /// Waits for something that comes in any case.
    private func wait(line: UInt = #line, until isThere: () -> Bool) {
        let end = ContinuousClock.now.advanced(by: .seconds(60))
        while !isThere() {
            guard ContinuousClock.now < end else { return XCTFail("never came", line: line) }
            usleep(200)
        }
    }

    private func tree(_ fans: [Int], _ file: URL, _ change: (inout PointerSearchSettings) -> Void = { _ in }) throws -> PointerSearch {
        try PointerSearch(try SearchRig.map(SearchRig.tree(fans), file), from: .init(address: SearchRig.heap + 8),
                          settings: SearchRig.settings { $0.depth = fans.count; change(&$0) })
    }

    // MARK: The same paths

    func testEverySettingGivesTheSameWithAnyNumberOfWorkers() throws {
        let rows = SearchRig.rows()
        var random = PointerMapSeed(state: 3194), found = 0, handedOut = 0
        for seed in 0..<3 as Range<UInt64> {
            let pairs = SearchRig.some(160, seed: 100 + seed), map = try SearchRig.map(pairs, file("map\(seed)"))
            for (at, target) in SearchRig.targets(pairs, seed: seed).enumerated() {
                for (name, change) in rows {
                    var settings = SearchRig.near
                    change(&settings)
                    let search = try PointerSearch(map, from: .init(address: target), settings: settings), one = alone(search)
                    XCTAssertEqual(Set(one.paths).count, one.paths.count)
                    for workers in [1, 2, 3, 8] {
                        let what = "map \(seed), target \(at), \(name), \(workers) workers"
                        let crew = crew(search, workers, queue: [1, 64][Int(random.next() % 2)],
                                        piece: [1, 3, 256][Int(random.next() % 3)], pieces: [1, 16][Int(random.next() % 2)])
                        let got = try run(crew, what)
                        check(got, one, what)
                        if workers == 1 {
                            XCTAssertTrue(got.paths == one.paths, "\(what): another order")
                            XCTAssertEqual(crew.seen.handedOut, 0, what)
                        }
                        found += got.paths.count
                        handedOut += crew.seen.handedOut
                    }
                }
            }
        }
        print("CREW \(found) paths, \(handedOut) branches handed out")
        XCTAssertGreaterThan(found, 16_000)
        XCTAssertGreaterThan(handedOut, 1000)
    }

    func testFewBranchesNoPointerAndAFullQueue() throws {
        // Paths, branches handed out at least and at most, the most that waited.
        let rows: [(String, [Int], queue: Int, least: Int, most: Int, waiting: Int)] = [
            ("nothing", [], 64, 0, 0, 0), ("one place", [1], 64, 0, 0, 0), ("a chain", [1, 1, 1, 1, 1, 1], 64, 1, 3, 1),
            ("two branches", [2, 1, 1], 64, 2, 2, 2), ("a full queue", [30, 3, 3, 3], 1, 1, 120, 1), ("no queue", [30, 3, 3, 3], 0, 0, 0, 0),
        ]
        for (number, row) in rows.enumerated() {
            let search = try PointerSearch(try SearchRig.map(SearchRig.tree(row.1), file("few\(number)")), from: .init(address: SearchRig.heap + 8),
                                           settings: SearchRig.settings { $0.depth = max(row.1.count, 3) })
            let one = alone(search), crew = crew(search, 8, queue: row.queue, piece: 4)
            XCTAssertEqual(one.paths.count, row.1.isEmpty ? 0 : row.1.reduce(1, *))
            let got = try run(crew, row.0)
            check(got, one, row.0)
            if row.queue == 0 { XCTAssertTrue(got.paths == one.paths, row.0) }
            let seen = crew.seen
            XCTAssertTrue((row.least...row.most).contains(seen.handedOut), "\(row.0): \(seen.handedOut)")
            XCTAssertLessThanOrEqual(seen.mostQueued, row.waiting, row.0)
        }

        // Round in a circle, the target in it and not in it: a branch knows what lies behind it.
        let p = SearchRig.program, h = SearchRig.heap, far: UInt64 = 0x1_0000
        let ring = try SearchRig.map(SearchRig.pairs([(p, h), (h, h + far), (h + far, h + 2 * far), (h + 2 * far, h)]), file("ring"))
        for (target, count) in [(h + 8, 2), (h, 1)] {
            let search = try PointerSearch(ring, from: .init(address: target), settings: SearchRig.settings { $0.depth = 10 })
            let one = alone(search), crew = crew(search, 8)
            XCTAssertEqual(one.paths.count, count)
            check(try run(crew), one, "ring")
            XCTAssertGreaterThan(crew.seen.handedOut, 1)
        }
    }

    /// Holds each thread that has had a branch until all have had one.
    private final class Gathering: @unchecked Sendable {
        private let gate = NSCondition(), all: Int
        private var visits: [ObjectIdentifier: Int] = [:]
        private(set) var isWrong = false
        init(_ all: Int) { self.all = all }

        var had: Int { gate.withLock { visits.values.count { $0 > 1 } } }

        func arrive() {
            gate.withLock {
                if Thread.isMainThread || Thread.current.qualityOfService != .utility { isWrong = true }
                visits[ObjectIdentifier(Thread.current), default: 0] += 1
                gate.broadcast()
                let end = Date(timeIntervalSinceNow: 60)
                while visits[ObjectIdentifier(Thread.current), default: 0] > 1, visits.values.count(where: { $0 > 1 }) < all {
                    guard gate.wait(until: end) else { return isWrong = true }
                }
            }
        }
    }

    func testAllGetSomethingWhenAllWorkLiesUnderOneBranch() throws {
        let search = try tree([1, 12, 4, 4, 2], file()), one = alone(search)
        XCTAssertEqual(one.paths.count, 384)
        for workers in [2, 4, 8] {
            let gathering = Gathering(workers)
            let got = try run(crew(search, workers, piece: 16, pieces: 16, arrives: { gathering.arrive() }), "\(workers) workers")
            check(got, one, "\(workers) workers")
            XCTAssertEqual(gathering.had, workers)
            XCTAssertFalse(gathering.isWrong)
        }
    }

    // MARK: The end

    func testStopLimitAndCancelAtEachPiece() throws {
        let map = try SearchRig.map(SearchRig.some(500, seed: 5), file()), workers = 4
        let settings = SearchRig.settings { $0.stopsAtStart = false }
        let search = try PointerSearch(map, from: .init(address: SearchRig.heap + 0x900), settings: settings)
        let all = Set(alone(search).paths)
        XCTAssertGreaterThan(all.count, 200)
        for round in 0..<240 {
            let size = [1, 1, 3][round % 3], last = 1 + round % 40, what = "round \(round)"

            // The one who says "no" gets nothing more, and what he does not get is counted.
            var got = try run(crew(search, workers, piece: size), what) { $0 < last }
            XCTAssertEqual(got.outcome.end, .stopped, what)
            XCTAssertEqual(got.pieces.count, last, what)
            XCTAssertLessThanOrEqual(got.paths.count + got.outcome.notGiven, all.count, what)
            XCTAssertLessThanOrEqual(got.outcome.notGiven, size * (2 + workers), what)
            XCTAssertTrue(Set(got.paths).count == got.paths.count && Set(got.paths).isSubset(of: all), what)

            var limited = settings
            limited.mostPaths = round < 238 ? 1 + round / 2 : all.count
            got = try run(crew(try PointerSearch(map, from: search.branch, settings: limited), workers, piece: size, pieces: 1 + round % 2), what)
            XCTAssertEqual(got.outcome.end, .limit, what)
            XCTAssertEqual(got.paths.count, limited.mostPaths, what)
            XCTAssertTrue(Set(got.paths).count == got.paths.count && Set(got.paths).isSubset(of: all), what)

            // So many paths are left that one more has to be waited for: the workers cannot be through.
            let cancelled = crew(search, workers, piece: size)
            var questions = 0
            got = try run(cancelled, what) { number in
                guard number == last else { return true }
                if round % 2 == 0 { cancelled.cancel() } else {
                    let done = DispatchSemaphore(value: 0)
                    Thread { cancelled.cancel(); done.signal() }.start()
                    done.wait()
                }
                questions = cancelled.progress.questions
                return true
            }
            XCTAssertEqual(got.outcome.end, .cancelled, what)
            XCTAssertEqual(got.outcome.notGiven, 0, what)
            XCTAssertGreaterThanOrEqual(got.pieces.count, last, what)
            XCTAssertLessThanOrEqual(got.pieces.count, last + 1 + workers, what)
            XCTAssertLessThanOrEqual(got.outcome.progress.questions - questions, workers * 2 * (PointerSearch.patience + 8), what)
            XCTAssertTrue(Set(got.paths).count == got.paths.count && Set(got.paths).isSubset(of: all), what)
        }

        // Which end it is when two come together: what the caller has got decides.
        let small = try tree([3, 1, 1], file("small")) { $0.mostPaths = 3 }, both = crew(small, workers)
        XCTAssertEqual(try run(both, each: { if $0 == 3 { both.cancel() }; return true }).outcome.end, .limit)
        XCTAssertEqual(try run(crew(small, workers), each: { $0 < 3 }).outcome.end, .stopped)
        // All pieces fit in, so the workers get to the end while the first one is held here.
        let late = crew(try tree([3, 1, 1], file("late")), workers, pieces: 9)
        let got = try run(late) { number in
            if number == 1 { self.wait { late.seen.threads == 0 } }
            late.cancel()
            return true
        }
        XCTAssertEqual(got.outcome.end, .done)
        XCTAssertEqual(got.paths.count, 3)
        XCTAssertEqual(late.progress, got.outcome.progress, "after the end")

        let early = crew(search, workers)
        early.cancel()
        let none = try run(early)
        XCTAssertEqual(none.outcome.end, .cancelled)
        XCTAssertEqual(none.outcome.progress, PointerSearchCrewProgress())
        XCTAssertEqual(none.pieces.count, 0)
    }

    func testTheNumberOfWorkersChangesWhileItRuns() throws {
        let search = try tree([3, 3, 3, 2], file()), one = alone(search)
        XCTAssertEqual(one.paths.count, 54)
        var random = PointerMapSeed(state: 8)
        for round in 0..<300 {
            let crew = crew(search, 1 + round % 4)
            check(try run(crew, "round \(round)") { _ in
                crew.workers = [0, 1, 2, 3, 8][Int(random.next() % 5)]
                return true
            }, one, "round \(round)")
        }
        XCTAssertEqual([-5, 0, 1, 64, 65, .max].map { crew(search, $0).workers }, [1, 1, 1, 64, 64, 64])
        XCTAssertTrue(PointerSearchCrew.workerNumbers.contains(PointerSearchCrew.usualWorkers))
    }

    /// Two branches far larger than the way to the next look. One worker too many has to wait in the middle of his.
    func testOneTooManyWaitsAndGoesOnLater() throws {
        let search = try tree([2, 8, 8, 8, 8], file()), one = alone(search)
        XCTAssertEqual(one.paths.count, 8192)
        for isCancelled in [false, true] {
            let crew = crew(search, 2)
            let got = try run(crew) { number in
                if number == 1 {
                    // Each is stuck with a path in his hand by then: nobody takes them.
                    self.wait { crew.progress.working == 2 }
                    crew.workers = 1
                }
                // One of them has given 2500 by now, so he has looked.
                if number == 5000 {
                    XCTAssertEqual(crew.seen.pauses, 1)
                    if isCancelled { crew.cancel() } else { crew.workers = 2 }
                }
                return true
            }
            if isCancelled { XCTAssertEqual(got.outcome.end, .cancelled) } else { check(got, one, "") }
            XCTAssertEqual(got.outcome.notGiven, 0)
        }
        // Never more again: he goes on when the other has ended.
        let last = crew(search, 2)
        check(try run(last) { if $0 == 1 { self.wait { last.progress.working == 2 }; last.workers = 1 }; return true }, one, "to the end with one")
        XCTAssertGreaterThan(last.seen.pauses, 0)
    }

    func testADamagedMapNeitherCrashesNorHoldsACrewUp() throws {
        let file = file(), count = Set(SearchRig.some(200, seed: 9)).count
        _ = try SearchRig.map(SearchRig.some(200, seed: 9), file)
        let whole = try [UInt8](Data(contentsOf: file))
        var random = PointerMapSeed(state: 77), found = 0, compared = 0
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
            for (target, depth) in [(SearchRig.heap + 0x600, 4), (0, 4), (.max, 4), (SearchRig.heap + 0x600, 10)] as [(UInt64, Int)] {
                let search = try PointerSearch(map, from: .init(address: target), settings: SearchRig.settings {
                    ($0.negativeOffsets, $0.stopsAtStart, $0.step, $0.startsInAppleLibraries) = (true, false, 1, true)
                    ($0.depth, $0.mostPaths) = (depth, 3000)
                })
                let crew = crew(search, 4, piece: 16, pieces: 4)
                let got = try run(crew, "round \(round)", progress: { if $0.questions > 100_000 { crew.cancel() } })
                XCTAssertFalse(got.paths.contains { path in
                    map.address(of: path.start).flatMap { map.trail(from: $0, offsets: path.offsets)?.last } != target
                }, "round \(round)")
                XCTAssertNotEqual(got.outcome.end, .stopped)
                found += got.paths.count
                guard got.outcome.end == .done else { continue }
                // One pair can be there twice here, and with it a path; then it is so with one worker too.
                let one = alone(search)
                check(got, one, "round \(round)")
                compared += 1
            }
        }
        XCTAssertGreaterThan(found, 1000)
        XCTAssertGreaterThan(compared, 20)
    }

    // MARK: Life

    func testOnceDroppedAndTwoOnOneMap() throws {
        let search = try tree([4, 4, 4, 4], file()), one = alone(search)
        let twice = crew(search, 3)
        func again() {
            do {
                _ = try twice.run { _ in XCTFail("the second gets a piece"); return false }
                XCTFail("it runs a second time")
            } catch { XCTAssertEqual(error, .startedBefore) }
        }
        check(try run(twice) { number in
            if number == 7 { again() }
            return true
        }, one, "started again while it runs")
        again()

        // Whoever called `run` keeps it. Nobody else has to, and nobody has it afterwards.
        var dropped: PointerSearchCrew? = crew(search, 3)
        weak var left = dropped
        var paths: [PointerPath] = []
        let outcome = try dropped?.run { paths += $0; dropped = nil; return true }
        XCTAssertTrue(outcome?.end == .done && paths.count == one.paths.count && Set(paths) == Set(one.paths))
        wait { left == nil }

        // A worker's own map holds the bytes, whoever else is gone.
        var whole: PointerMap? = try SearchRig.map(SearchRig.pairs([(SearchRig.program, SearchRig.heap)]), file("twin"))
        let twin = try XCTUnwrap(whole?.twin())
        whole = nil
        XCTAssertEqual(twin.value(at: SearchRig.program), SearchRig.heap)
        XCTAssertEqual(twin.spot(of: SearchRig.program + 0x41), PointerMapSpot(library: 1, segment: 1, offset: 1))

        final class Results: @unchecked Sendable {
            let lock = NSLock()
            var all: [(Set<PointerPath>, PointerSearchCrewOutcome)] = []
        }
        for _ in 0..<50 {
            let results = Results()
            DispatchQueue.concurrentPerform(iterations: 3) { _ in
                var paths: [PointerPath] = []
                guard let outcome = try? PointerSearchCrew(search, workers: 3).run(found: { paths += $0; return true }) else { return }
                results.lock.withLock { results.all.append((Set(paths), outcome)) }
            }
            XCTAssertEqual(results.all.count, 3)
            for (paths, outcome) in results.all {
                XCTAssertTrue(paths == Set(one.paths) && outcome.end == .done && outcome.progress.paths == one.paths.count)
            }
        }
    }

    func testProgressComesNoMoreOftenThanItsPace() throws {
        let search = try tree([4, 8, 8, 8], file()), clock = ContinuousClock()
        for pace in [Duration.milliseconds(1), .milliseconds(5), .seconds(3600)] {
            let crew = crew(search, 3, pace: pace)
            var reports = 0
            let began = clock.now
            _ = try run(crew, progress: { _ in reports += 1 })
            XCTAssertLessThanOrEqual(reports, 1 + Int(began.duration(to: clock.now) / pace))
        }
        XCTAssertEqual(PointerSearchCrew.Limits().pace, .milliseconds(250))
    }

    // MARK: Measured, not judged

    func testHowMuchFasterMoreWorkersAre() throws {
        guard ProcessInfo.processInfo.environment["PROSPER_HEAVY_TESTS"] == "1" else { throw XCTSkip("heavy only") }
        let (map, targets) = try SearchRig.million(file()), clock = ContinuousClock()
        for (number, target) in targets.enumerated() {
            let search = try PointerSearch(map, from: .init(address: target), settings: SearchRig.settings { $0.depth = 7 })
            var single: PointerSearchOutcome?
            let alone = clock.measure { single = search.run { _ in true } }
            print("CREW target \(number), no crew: \(single?.progress.questions ?? 0) questions, \(alone)")
            for workers in [1, 2, 4, 8] {
                let crew = PointerSearchCrew(search, workers: workers)
                var paths = 0, outcome: PointerSearchCrewOutcome?
                let time = try clock.measure { outcome = try crew.run { paths += $0.count; return true } }
                XCTAssertEqual(outcome?.progress.questions, single?.progress.questions)
                XCTAssertEqual(paths, single?.progress.paths)
                print("CREW target \(number), \(workers) workers: \(outcome?.progress.questions ?? 0) questions, \(paths) paths, "
                    + "\(crew.seen.handedOut) handed out, \(time)")
            }
        }
    }
}
