import Foundation
@testable import ProcessMemoryCore
@testable import ProcessMemoryToolAppSide
@testable import ProcessMemoryToolCore
import ProsperAppStageCore
import XCTest

/// #3628: a search for paths that was stopped goes on: what all its parts find together, and what ends the rest of it. The programs are made up.
final class ProcessMemoryPointerPathsRestTests: XCTestCase {
    private typealias Tool = ProcessMemoryPointerPathsToolTests

    /// A path as the file tells it, whatever number its library has there.
    private struct Way: Hashable { let library: String, distance: UInt64?, offsets: [Int64] }
    private func ways(_ held: PointerPathsHeld) -> [Way] {
        (0..<held.count).compactMap { held.results.row($0) }.map { Way(library: held.results.libraries[$0.library].path, distance: held.results.distance(of: $0), offsets: $0.offsets) }
    }

    private enum Stop: CaseIterable { case limit, size, cancel, byTurns }

    /// Stopped at each limit, at each block of the file, or both in turn, and gone on with until nothing is left.
    func testStoppedAtEveryStepItFindsWhatOneSearchFinds() throws {
        let folder = tempDir(), map = try SearchRig.map(SearchRig.tree([20, 20, 4]), folder.appendingPathComponent("maps/a.map")), room = PointerMapRoom(folder: folder.appendingPathComponent("paths"))
        var wish = MemoryPathsWish(target: SearchRig.heap + 8)
        wish.settings.depth = 3
        let whole = try PointerPathsJob(map, wish, room: room) { 1 << 50 }.run { _ in XCTFail("asked") }
        XCTAssertTrue(whole.rest == nil)
        let plain = Set(ways(whole.held))
        XCTAssertEqual(plain.count, 1600)

        for stop in Stop.allCases {
            for workers in [1, 3] {
                var wish = wish, limits = PointerResultsWriter.Limits()
                if stop == .limit || stop == .byTurns { wish.settings.mostPaths = 1 }
                if stop == .size { limits.file = 3000 }
                var last: (held: PointerPathsHeld, rest: PointerPathsRest)?, rounds = 0, ends: Set<MemoryPathsFound.End> = []
                while rounds < 400 {
                    let current = Shared<PointerPathsJob?>(nil), before = last.map { ways($0.held) } ?? [], cancels = stop == .cancel || stop == .byTurns && rounds % 2 == 1
                    // The disk is asked for each block: only behind the copied ones, or no part would come further.
                    let free: @Sendable () -> UInt64 = {
                        if cancels, let job = current.value, (job.progress?.paths ?? 0) > UInt64(before.count) { job.cancel() }
                        return 1 << 50
                    }
                    let job = last.map { PointerPathsJob(map, nil, goingOn: $0.rest, after: $0.held, room: room, workers: workers, freeSpace: free) }
                        ?? PointerPathsJob(map, wish, room: room, limits: limits, workers: workers, freeSpace: free)
                    job.block = 1 << 10
                    current.value = job
                    let share = last?.rest.share ?? 0
                    XCTAssertEqual(job.progress?.share, share)
                    let (held, end, rest) = try job.run { XCTAssertTrue(job.answer($0.number, goOn: false)) }
                    current.value = nil
                    rounds += 1
                    ends.insert(end)
                    let now = ways(held)
                    XCTAssertEqual(Array(now.prefix(before.count)), before, "the new list begins with the old one")
                    XCTAssertEqual(Set(now).count, now.count, "none twice")
                    XCTAssertEqual(rest == nil, end == .done, "\(stop) \(workers) \(end)")
                    guard let rest else {
                        XCTAssertEqual(Set(now), plain, "\(stop), \(workers) workers, \(rounds) parts")
                        break
                    }
                    XCTAssertGreaterThanOrEqual(rest.share, share, "it does not go back")
                    last = (held, rest)
                }
                XCTAssertGreaterThan(rounds, 2, "\(stop), \(workers)")
                XCTAssertTrue(ends.contains(.done))
                switch stop {
                case .limit: XCTAssertTrue(ends.contains(.paths) && !ends.contains(.cancelled))
                case .size: XCTAssertTrue(ends.contains(.size))
                case .cancel: XCTAssertTrue(ends.contains(.cancelled))
                case .byTurns: XCTAssertTrue(ends.contains(.paths))
                }
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: room.folder.path), [], "nothing has a name")
    }

    /// The old list and the rest are good for another try.
    func testAPartThatComesToNothingLeavesTheOldListAndTheRest() throws {
        let folder = tempDir(), room = PointerMapRoom(folder: folder.appendingPathComponent("paths"))
        let map = try SearchRig.map(SearchRig.tree([20, 20, 4]), folder.appendingPathComponent("maps/a.map")), other = try SearchRig.map(SearchRig.tree([20, 20, 5]), folder.appendingPathComponent("maps/b.map"))
        var wish = MemoryPathsWish(target: SearchRig.heap + 8)
        (wish.settings.depth, wish.settings.mostPaths) = (3, 1000)
        let first = PointerPathsJob(map, wish, room: room) { 1 << 50 }, part = try first.run { _ = first.answer($0.number, goOn: false) }, rest = try XCTUnwrap(part.rest)
        func more(_ map: PointerMap, free: UInt64 = 1 << 50, cancels: Bool = false) throws -> Int {
            let job = PointerPathsJob(map, nil, goingOn: rest, after: part.held, room: room) { free }
            if cancels { job.cancel() }
            return try job.run { _ in XCTFail("nothing is asked") }.held.count
        }
        XCTAssertThrowsError(try more(map, free: 0)) { XCTAssertEqual($0 as? PointerMapFault, .diskFull) }
        XCTAssertThrowsError(try more(map, free: PointerResultsWriter.Limits().free + 2000)) { XCTAssertEqual($0 as? PointerMapFault, .diskFull, "in the middle of the copy") }
        XCTAssertThrowsError(try more(map, cancels: true)) { XCTAssertEqual($0 as? PointerMapFault, .cancelled) }
        XCTAssertThrowsError(try more(other)) { XCTAssertEqual($0 as? PointerMapFault, .missing, "another map") }
        XCTAssertEqual(part.held.count, 1000)
        XCTAssertEqual(try more(map), 1600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: room.folder.path), [])
    }

    // MARK: in the tool

    /// Stopped at two of the five ways.
    private func stopped() throws -> Tool.Rig {
        let rig = try Tool.Rig(tempDir())
        try rig.makeMap()
        XCTAssertEqual(try rig.work.answer(.pathsGoOn()), .refused(.restGone), "none was stopped")
        XCTAssertEqual(try rig.work.answer(.pathsStart(Tool.wish(2))), .started)
        XCTAssertEqual(rig.next(), Tool.asks(1, 2))
        XCTAssertEqual(try rig.work.answer(.pathsGoOn()), .refused(.pathsRun))
        XCTAssertEqual(try rig.work.answer(.pathsAnswer(1, goOn: false)), .heard)
        XCTAssertEqual(rig.next(), Tool.found(2, .paths))
        XCTAssertNotNil(rig.restAt.value)
        return rig
    }

    func testTheToolGoesOnWithTwiceAsMuchAndThenNothingIsLeft() throws {
        let rig = try stopped()
        XCTAssertEqual(try rig.work.answer(.pathsGoOn()), .started)
        XCTAssertEqual(rig.next(), Tool.asks(1, 4), "to go on is to have said so at the limit")
        rig.work.cancel()
        XCTAssertEqual(rig.next(), Tool.found(4, .paths))
        XCTAssertEqual(try rig.page()?.rows.count, 4)
        XCTAssertEqual(try rig.work.answer(.pathsGoOn()), .started)
        XCTAssertEqual(rig.next(), Tool.found(5, .done))
        XCTAssertNil(rig.restAt.value)
        XCTAssertEqual(try rig.page()?.rows.map(\.offsets), Tool.known.map(\.offsets))
        XCTAssertEqual(try rig.work.answer(.pathsGoOn()), .refused(.restGone), "it was done")
        XCTAssertEqual(rig.names(), [])
    }

    func testTheRestGoesWithItsMapAndWithItsList() throws {
        let ends: [(String, (Tool.Rig) throws -> Void)] = [
            ("a new map", { try $0.makeMap() }),
            ("a new search", { rig in
                XCTAssertEqual(try rig.work.answer(.pathsStart(Tool.wish())), .started)
                XCTAssertEqual(rig.next(), Tool.found(5, .done))
            }),
            ("a check", { rig in
                XCTAssertEqual(try rig.work.answer(.checkPaths(Tool.target)), .started)
                guard case .pathsChecked? = rig.next() else { return XCTFail("not checked") }
            }),
            ("another list", { rig in
                guard case .handed(let handed) = try rig.work.answer(.handPaths), case .pathsTaken = try rig.work.answer(.takePaths(handed)) else { return XCTFail("not taken") }
            }),
            ("the end of the program", { $0.work.clear() }),
        ]
        for (what, end) in ends {
            let rig = try stopped()
            XCTAssertTrue(rig.work.paths.hasRest)
            try end(rig)
            XCTAssertFalse(rig.work.paths.hasRest, what)
            XCTAssertEqual(try rig.work.answer(.pathsGoOn()), .refused(.restGone), what)
        }
        // A new map that is not even begun takes nothing.
        let rig = try stopped()
        XCTAssertEqual(try rig.work.answer(.mapStart(MemoryMapWish(step: 3))), .refused(.badStep))
        XCTAssertTrue(rig.work.paths.hasRest)
    }

    func testWithoutRoomTheListAndTheRestStay() throws {
        let rig = try stopped(), before = try rig.page()?.rows.map(\.offsets)
        rig.free.value = 0
        XCTAssertEqual(try rig.work.answer(.pathsGoOn()), .started)
        XCTAssertEqual(rig.next(), .pathsStopped(.freeSpace, limit: PointerResultsWriter.Limits().free))
        XCTAssertEqual(try rig.page()?.rows.map(\.offsets), before)
        rig.free.value = 1 << 50
        XCTAssertEqual(try rig.work.answer(.pathsGoOn()), .started)
        XCTAssertEqual(rig.next(), Tool.asks(1, 4))
        XCTAssertEqual(try rig.work.answer(.pathsAnswer(1, goOn: true)), .heard)
        XCTAssertEqual(rig.next(), Tool.found(5, .done))
    }

    // MARK: the wire

    func testTheFramesOfIt() {
        func answer(_ frame: [UInt8], isCall: Bool) -> StageDecoder.Problem? {
            var decoder = LabDecoder(longest: isCall ? LabWire.longestCall : LabWire.longestReply)
            decoder.push(StageLoad(bytes: frame, cargo: .none))
            do throws(StageDecoder.Problem) { _ = try decoder.next(); return nil } catch { return error }
        }
        XCTAssertEqual(LabWire.frame(.call(7, .pathsGoOn(starts: [2]))), [0, 0, 0, 12, 21, 5, 0, 0, 0, 7, 31, 1, 0, 0, 0, 2])
        let found = LabWire.frame(.news(.pathsFound(MemoryPathsFound(count: 3, end: .cancelled, restAt: 258))))
        XCTAssertEqual(Array(found.suffix(3)), [1, 1, 2])
        XCTAssertNil(answer(found, isCall: false))
        for wrong in [MemoryPathsFound(count: 3, end: .done, restAt: 5), MemoryPathsFound(count: 3, end: .cancelled, restAt: 1001)] {
            XCTAssertEqual(answer(LabWire.frame(.news(.pathsFound(wrong))), isCall: false), .payload, "\(wrong)")
        }
        XCTAssertFalse(LabCall.pathsGoOn(starts: [1, 1]).fits)
        XCTAssertFalse(LabCall.pathsGoOn(starts: Array(1...17)).fits)
        XCTAssertFalse(LabCall.pathsGoOn().isOnlyReading)
        XCTAssertEqual(try LabCall.of(.goOnPaths(starts: [2, 1])), .pathsGoOn(starts: [2, 1]))
        XCTAssertThrowsError(try LabCall.of(.goOnPaths(starts: [0]))) { XCTAssertEqual($0 as? MemoryNo, .noStart) }
    }
}
