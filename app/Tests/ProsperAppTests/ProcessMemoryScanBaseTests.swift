import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3458: a next scan over what the first one or any kept one saw, and one that runs again and again.
final class ProcessMemoryScanBaseTests: XCTestCase {
    private static let start: UInt64 = 0x10000, page = UInt64(FakeTarget.page)
    private let a = start + 8, b = start + 5 * page

    private func next(_ session: ScanSession, _ rule: ScanRule, base: Int?) throws -> ScanEnd? { try ending { try session.next(rule, base: base, done: $0) } }
    private func values(_ session: ScanSession, base: Int?) throws -> [Int32] {
        guard case .success(let places) = try session.places(from: 0, limit: 100, base: base) else { return [-1] }
        return places.map { $0.bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) } }
    }
    private func put(_ target: FakeTarget, _ first: Int32, _ second: Int32) {
        target.put(first, at: a)
        target.put(second, at: b)
    }

    // MARK: the base

    func testANextScanComparesWithTheOneThatIsMeant() throws {
        let target = FakeTarget(pages: 6), session = ScanSession(memory: target, settings: scanSettings(tempDir()))
        put(target, 10, 10)
        XCTAssertEqual(try first(session, scanRule(.unknown)), .done)
        put(target, 20, 20)
        XCTAssertEqual(try next(session, scanRule(.changed)), .done)
        put(target, 30, 5)
        XCTAssertEqual(try next(session, scanRule(.changed)), .done)
        XCTAssertEqual(session.kept, [1, 2, 3])
        for (base, want) in [(nil, [30, 5]), (3, [30, 5]), (2, [20, 20]), (1, [10, 10])] as [(Int?, [Int32])] {
            XCTAssertEqual(try values(session, base: base), want, "the values shown are those of \(String(describing: base))")
        }
        // Now 15 and 7: down since the last, down since the second, up and down since the first.
        put(target, 15, 7)
        for (base, want) in [(nil, [b]), (2, []), (1, [a])] as [(Int?, [UInt64])] {
            XCTAssertEqual(try next(session, scanRule(.up), base: base), .done)
            XCTAssertEqual(try addresses(session), want, "\(String(describing: base))")
            XCTAssertTrue(session.undo())
            XCTAssertEqual(session.kept, [1, 2, 3], "the step back brings back what can be compared with")
        }
        XCTAssertEqual(try next(session, scanRule(.up), base: 1), .done)
        XCTAssertEqual(session.kept, [1, 2, 3, 7], "no number comes twice")
    }

    func testABaseThatIsNotKeptIsRefusedAndNeverTheLastOne() throws {
        let target = FakeTarget(pages: 1), session = ScanSession(memory: target, settings: scanSettings(tempDir()))
        XCTAssertEqual(try first(session, scanRule(.unknown)), .done)
        XCTAssertEqual(try first(session, scanRule(.unknown)), .done)
        XCTAssertEqual(session.kept, [2])
        for gone in [1, 3, 0, -1, .max] {
            XCTAssertThrowsError(try session.next(scanRule(.same), base: gone) { _ in }) { XCTAssertEqual($0 as? ScanRefusal, .baseGone) }
            guard case .failure(.baseGone) = try session.places(from: 0, limit: 1, base: gone) else { return XCTFail("rows of \(gone)") }
        }
        XCTAssertEqual(try next(session, scanRule(.same), base: 2), .done, "nothing was left running")
    }

    /// Each way a block is written: many and few hits, several types, text, several values together.
    func testTheValuesOfAnEarlierScanFitTheHitsOfALaterOne() throws {
        let english = Locale(identifier: "en_US")
        let rules: [(String, ScanRule)] = [
            ("one type", try scanRule(.exact, "7")), ("all types", try ScanRule(.exact, allNumbers: "7", rounding: .near, locale: english)),
            ("bytes", try ScanRule(.exact, searchBytes: "07 00 00 00")), ("bits", try ScanRule(.exact, searchBits: "111")), ("together", try ScanRule(.exact, searchLine: "4:7 4:7")),
        ]
        for (what, rule) in rules {
            for every in [1, 2, 400] {
                let count = 6 * FakeTarget.page / 4
                let target = FakeTarget(pages: 6), session = ScanSession(memory: target, settings: scanSettings(tempDir()))
                for index in 0..<count where index / 2 % every == 0 { target.put(Int32(7), at: Self.start + UInt64(index * 4)) }
                XCTAssertEqual(try first(session, rule), .done, what)
                let all = session.result?.count ?? 0
                for index in stride(from: 3, to: count, by: 7) { target.put(Int32(9), at: Self.start + UInt64(index * 4)) }
                XCTAssertEqual(try next(session, rule), .done, what)
                XCTAssertLessThan(session.result?.count ?? 0, all, what)
                XCTAssertGreaterThan(session.result?.count ?? 0, 0, what)
                func told(_ base: Int?) throws -> [String] {
                    guard case .success(let places) = try session.places(from: 0, limit: .max, base: base) else { return [] }
                    return places.map { "\($0.address) \($0.bytes)" }
                }
                let now = try told(nil)
                XCTAssertTrue(try told(1) == now, "\(what), \(every): the same values at the same places")
                XCTAssertEqual(try next(session, rule, base: 1), .done, what)
                XCTAssertTrue(try told(nil) == now, "\(what), \(every): only among the hits of the last one")
            }
        }
    }

    // MARK: room

    private func full(_ pages: UInt64) -> (ScanSession, FakeTarget) {
        let sevens = [Int32](repeating: 7, count: 8 * FakeTarget.page / 4).withUnsafeBytes(Array.init)
        var settings = scanSettings(tempDir())
        settings.limits.disk = pages * Self.page
        let target = FakeTarget([(Self.start, sevens)])
        return (ScanSession(memory: target, settings: settings), target)
    }

    func testWithoutRoomTheOldestGoesAndTheFirstOnlyWhenNoOtherIsLeft() throws {
        var (session, _) = full(24)
        XCTAssertEqual(try first(session, scanRule(.unknown)), .done)
        for _ in 0..<2 { XCTAssertEqual(try next(session, scanRule(.same)), .done) }
        XCTAssertEqual(session.kept, [1, 2, 3], "all three fit")
        XCTAssertEqual(session.takeDropped(), [])
        XCTAssertEqual(try next(session, scanRule(.same)), .done)
        XCTAssertEqual(session.kept, [1, 3, 4])
        XCTAssertEqual(session.takeDropped(), [2])
        XCTAssertEqual(session.takeDropped(), [], "said once")

        (session, _) = full(16)
        XCTAssertEqual(try first(session, scanRule(.unknown)), .done)
        for _ in 0..<2 { XCTAssertEqual(try next(session, scanRule(.same)), .done) }
        XCTAssertEqual(session.kept, [2, 3])
        XCTAssertEqual(session.takeDropped(), [1], "never without a word")
        XCTAssertThrowsError(try session.next(scanRule(.same), base: 1) { _ in }) { XCTAssertEqual($0 as? ScanRefusal, .baseGone) }
    }

    func testAScanThatNeedsRoomTakesItFromAnOldOneButNotFromItsBase() throws {
        for base in [nil, 1] {
            let (session, target) = full(23)
            XCTAssertEqual(try first(session, scanRule(.unknown)), .done)
            XCTAssertEqual(try next(session, scanRule(.same)), .done)
            XCTAssertEqual(try next(session, scanRule(.exact, "8")), .done, "no hit, no room")
            XCTAssertTrue(session.undo())
            XCTAssertEqual(session.kept, [1, 2])
            let end = try next(session, scanRule(.same), base: base)
            if base == nil {
                XCTAssertEqual(end, .done)
                XCTAssertEqual(session.kept, [2, 4])
                XCTAssertEqual(session.takeDropped(), [1])
            } else {
                XCTAssertEqual(end, .stopped(.disk(limit: 23 * Self.page)))
                XCTAssertEqual(session.kept, [1, 2])
            }
            withExtendedLifetime(target) {}
        }
    }

    // MARK: again and again

    private func quick() -> ScanSettings {
        var settings = scanSettings(tempDir())
        settings.repeatPause = 0.01
        return settings
    }
    private func sevens(_ count: Int) -> FakeTarget {
        let target = FakeTarget(pages: 1)
        for index in 0..<count { target.put(Int32(7), at: Self.start + UInt64(index * 4)) }
        return target
    }

    func testARepeatedScanIsOneStepUntilItIsCancelled() throws {
        let target = sevens(5), session = ScanSession(memory: target, settings: quick()), rule = try scanRule(.exact, "7")
        XCTAssertEqual(try first(session, rule), .done)
        let counts = Shared<[Int]>([]), others = Shared<[Bool]>([])
        let end = try ending { done in
            try session.next(rule, again: { [weak session] result in
                let run = counts.change { $0.append(result.count); return $0.count }
                // One less with each run, so that it also ends when the cancel is lost.
                target.put(Int32(0), at: Self.start + UInt64((run - 1) * 4))
                guard let session else { return }
                var isRefused = false
                do throws(ScanRefusal) { try session.next(rule) { _ in } } catch { isRefused = error == .alreadyScanning }
                others.change { $0 += [isRefused, !session.undo(), session.progress != nil] }
                if run == 3 { session.cancel() }
            }, done: done)
        }
        XCTAssertEqual(end, .done, "what it found is the result")
        XCTAssertEqual(counts.value, [5, 4, 3], "and no run after the cancel")
        XCTAssertFalse(others.value.contains(false), "nothing else runs between two runs")
        XCTAssertEqual(session.result?.count, 3)
        XCTAssertEqual(session.kept, [1, 2])
        XCTAssertTrue(session.undo())
        XCTAssertEqual(session.result?.count, 5)
        XCTAssertFalse(session.undo(), "one step for all runs")
    }

    func testEachRunComparesWithTheRunBeforeOrWithTheChosenBase() throws {
        for (base, want) in [(nil, 1), (1, 2)] as [(Int?, Int)] {
            let target = sevens(2), session = ScanSession(memory: target, settings: quick()), runs = Shared(0)
            XCTAssertEqual(try first(session, scanRule(.exact, "7")), .done)
            for index in 0..<2 { target.put(Int32(8), at: Self.start + UInt64(index * 4)) }
            let end = try ending { done in
                try session.next(scanRule(.up), base: base, again: { [weak session] _ in
                    // The first goes on rising, the second stays at 8.
                    let run = runs.change { $0 += 1; return $0 }
                    target.put(Int32(8 + run), at: Self.start)
                    if run == 3 { session?.cancel() }
                }, done: done)
            }
            XCTAssertEqual(end, .done)
            XCTAssertEqual(session.result?.count, want, "\(String(describing: base))")
        }
    }

    func testWithNothingLeftItEndsByItself() throws {
        let target = sevens(2), session = ScanSession(memory: target, settings: quick()), rule = try scanRule(.exact, "7"), runs = Shared(0)
        XCTAssertEqual(try first(session, rule), .done)
        let end = try ending { done in
            try session.next(rule, again: { _ in
                runs.change { $0 += 1 }
                for index in 0..<2 { target.put(Int32(0), at: Self.start + UInt64(index * 4)) }
            }, done: done)
        }
        XCTAssertEqual(end, .done)
        XCTAssertEqual(runs.value, 1)
        XCTAssertEqual(session.result?.count, 0)
        XCTAssertNil(session.progress)
        XCTAssertTrue(session.undo())
        XCTAssertEqual(session.result?.count, 2)
    }

    func testWhatEndsARepeatedScan() throws {
        let rule = try scanRule(.exact, "7")
        for way in ["cancelled in the first run", "cleared", "dropped", "the target is gone"] {
            let target = sevens(2), settings = quick(), held = Shared<ScanSession?>(ScanSession(memory: target, settings: settings))
            XCTAssertEqual(try first(XCTUnwrap(held.value), rule), .done)
            if way == "cancelled in the first run" { target.onRead = { _ in held.value?.cancel() } }
            let runs = Shared(0)
            let end = try ending { done in
                try held.value?.next(rule, again: { _ in
                    runs.change { $0 += 1 }
                    switch way {
                    case "cleared": held.value?.clear()
                    case "dropped": held.value = nil
                    default: target.end()
                    }
                }, done: done)
            }
            if way == "the target is gone" {
                XCTAssertNotEqual(end, .done, way)
                XCTAssertNotEqual(end, .stopped(.cancelled), way)
                XCTAssertEqual(held.value?.kept, [1, 2], "what the last whole run found stays")
            } else {
                XCTAssertEqual(end, .stopped(.cancelled), way)
                XCTAssertEqual(held.value?.kept ?? [], way == "cleared" || way == "dropped" ? [] : [1], way)
            }
            XCTAssertEqual(runs.value, way == "cancelled in the first run" ? 0 : 1, way)
            XCTAssertEqual(settings.buffers.live, 0, way)
        }
    }
}
