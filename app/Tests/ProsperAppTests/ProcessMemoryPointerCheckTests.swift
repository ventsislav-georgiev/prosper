import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3480: found paths are followed again in a made-up program that was "started again".
final class ProcessMemoryPointerCheckTests: XCTestCase {
    private typealias Rig = PointerCheckRig
    private typealias World = PointerCheckWorld
    private var folder = URL(fileURLWithPath: "/")
    private var new = URL(fileURLWithPath: "/")
    private let program = "/Users/example/Game.app/Game", own = "/Users/example/libOwn.dylib"

    override func setUp() {
        folder = tempDir("check")
        new = folder.appendingPathComponent("paths/new.paths")
    }

    private func inFolder() throws -> [String] { try PointerMapRig.inFolder(new) }

    // MARK: Goals

    /// Of each eight paths two lead to the value; one to another place with the same number, one to one with a number beside
    /// it, one to one far from it; one to what cannot be read; two are broken on the way.
    private func laid(_ paths: [PointerPath], _ world: World, _ numbers: [UInt64]) -> [Int] {
        for (number, path) in paths.enumerated() {
            let kind = number % 8
            let places = world.lay(path, to: kind < 5 ? world.place(UInt64(max(0, kind - 1))) : kind == 5 ? world.nowhere + 8 : world.place(0))
            if kind == 6 { world.put(world.nowhere + 64, at: places.last ?? 0) }
            if kind == 7 { world.put(0, at: places.first ?? 0) }
        }
        for (place, number) in numbers.enumerated() { world.put(number, at: world.place(UInt64(place))) }
        return paths.indices.map { $0 % 8 }
    }

    func testEachGoalKeepsWhatLeadsThereInTheOldOrder() throws {
        let paths = (0..<80).map { Rig.path($0) }, old = try Rig.results(paths, folder)
        XCTAssertTrue(old.results.checked == nil)
        func float(_ number: Float) -> UInt64 { UInt64(number.bitPattern) | 0xABCD << 32 }
        let posix = Locale(identifier: "en_US_POSIX")
        // The value itself, the same elsewhere, one beside it, one far from it; and which kinds stay.
        let rows: [(String, (World) throws -> PointerCheckGoal, [UInt64], Set<Int>)] = [
            ("address", { .address($0.place(0)) }, [5, 5, 5, 5], [0, 1]),
            ("readable", { _ in .readable }, [5, 5, 5, 5], [0, 1, 2, 3, 4]),
            ("int32", { _ in try .near("-5", as: .int32, locale: posix) },
             [0x1_FFFF_FFFB, 0xFFFF_FFFB, 0xFFFF_FFFC, 5], [0, 1, 2]),
            ("uint64", { _ in try .near("4294967301", as: .uint64, locale: posix) }, [1 << 32 | 5, 1 << 32 | 5, 5, 1 << 32], [0, 1, 2]),
            ("float", { _ in try .near("12.5", as: .float, locale: posix) }, [float(12.5), float(12.41), float(12.6), float(12.7)], [0, 1, 2, 3]),
            ("double", { _ in try .near("-3", as: .double, locale: posix) },
             [(-3.0).bitPattern, (-3.9).bitPattern, (-4.1).bitPattern, Double.nan.bitPattern], [0, 1, 2]),
        ]
        for (slide, row) in rows.enumerated() {
            for piece in [1, 7, 1 << 14] {
                let world = World(slide: UInt64(slide) + 1), kinds = laid(paths, world, row.2), what = "\(row.0), \(piece)"
                let goal = try row.1(world), before = Date()
                let check = Rig.check(old.results, world.ground(), PointerCheckWish(goal), to: new, piece: piece)
                let done = try XCTUnwrap(Rig.done(check.run()), what), wanted = paths.indices.filter { row.3.contains(kinds[$0]) }
                let results = try PointerResults(opening: new)
                try results.check()
                XCTAssertEqual(Rig.numbers(results), wanted, what)
                XCTAssertEqual([done.before, done.kept, done.dropped], [80, wanted.count, 80 - wanted.count], what)
                XCTAssertTrue(done.missing.isEmpty && done.changed.isEmpty && done.proposed.isEmpty, what)
                XCTAssertEqual([check.progress.done, check.progress.all, check.progress.kept], [80, 80, wanted.count], what)
                // The rest of the file is that of the old one, and what it was checked against.
                XCTAssertTrue(PointerResultsRig.told(results) == wanted.map { PointerResultsRig.told(paths[$0], world.libraries) }, what)
                XCTAssertTrue(results.settings == old.results.settings && results.mapMade == old.results.mapMade, what)
                XCTAssertTrue(results.end == .limit && results.target == 0x7777 && results.program == old.results.program && results.starts == 3, what)
                let checked = try XCTUnwrap(results.checked, what)
                XCTAssertTrue(!checked.isMap && checked.program == PointerMapRig.program, what)
                XCTAssertEqual(checked.address, row.0 == "address" ? world.place(0) : nil, what)
                XCTAssertTrue(abs(checked.at.timeIntervalSince(before)) < 3600, what)
                XCTAssertTrue(try Data(contentsOf: old.file) == old.bytes, what)
                XCTAssertEqual(try inFolder(), ["new.paths", "old.paths"], what)
                try FileManager.default.removeItem(at: new)
            }
        }
    }

    func testAPathBrokenAtEachStep() throws {
        // Five steps.
        let path = Rig.path(8), old = try Rig.results([path], folder)
        func kept(_ goal: PointerCheckGoal?, _ change: (World, [UInt64]) -> Void) throws -> Int? {
            let world = World(slide: 3), end = world.place(1) + 4
            change(world, world.lay(path, to: end))
            let done = Rig.done(Rig.check(old.results, world.ground(), PointerCheckWish(goal ?? .address(end)), to: new).run())
            try FileManager.default.removeItem(at: new)
            return done?.kept
        }
        for goal in [nil, .readable] as [PointerCheckGoal?] {
            XCTAssertEqual(try kept(goal) { _, _ in }, 1)
            for step in 0..<5 {
                // To nowhere, and to nought: before the first address where the offset is below zero.
                for value in [{ $0.nowhere + 64 }, { _ in 0 }] as [(World) -> UInt64] {
                    XCTAssertEqual(try kept(goal) { $0.put(value($0), at: $1[step]) }, 0, "step \(step)")
                }
            }
        }
        XCTAssertTrue(PointerCheckFollower.sum(.max, 1) == nil && PointerCheckFollower.sum(0, -1) == nil)
        XCTAssertTrue(PointerCheckFollower.sum(.max, .min) == 1 << 63 - 1 && PointerCheckFollower.sum(5, .max) == 1 << 63 + 4)
        // The page of the start, and that of all steps after it.
        XCTAssertEqual(try kept(nil) { world, _ in world.target.spoil(page: world.data[0]) }, 0)
        XCTAssertEqual(try kept(nil) { world, _ in world.target.spoil(page: world.heap) }, 0)
        // An end that cannot be read is still the address.
        XCTAssertEqual(try kept(nil) { world, _ in world.target.spoil(page: world.nowhere - World.page) }, 1)
        XCTAssertEqual(try kept(.readable) { world, _ in world.target.spoil(page: world.nowhere - World.page) }, 0)
    }

    func testBitsAboveAnAddressAreCutAsInTheMap() throws {
        let path = Rig.path(8), old = try Rig.results([path], folder), world = World(slide: 2)
        for (bits, signs, kept) in [(0x0012 << 48, true, 1), (0x8012 << 48, true, 1), (0x0012 << 48, false, 1),
                                    (0x8012 << 48, false, 0)] as [(UInt64, Bool, Int)] {
            world.lay(path, to: world.place(0), bits: bits)
            let end = Rig.check(old.results, world.ground(hasSignatures: signs), PointerCheckWish(.address(world.place(0))), to: new).run()
            XCTAssertEqual(Rig.done(end)?.kept, kept, "\(signs)")
            try FileManager.default.removeItem(at: new)
        }
    }

    func testAPageIsReadOnceForAllOfAStepAndAValueOverItsBorderIsWhole() throws {
        let paths = (0..<400).map { Rig.path($0 * 10 + 8, in: 0) }, old = try Rig.results(paths, folder), world = World(slide: 1)
        for path in paths { world.lay(path, to: world.place(0)) }
        let done = Rig.done(Rig.check(old.results, world.ground(), PointerCheckWish(.address(world.place(0))), to: new, piece: 400).run())
        XCTAssertEqual(done?.kept, 400)
        // The starts lie in two pages, the 1,600 other pointers in two.
        XCTAssertLessThanOrEqual(world.target.reads, 2 + 4 * 2)

        let border = PointerPath(start: PointerMapSpot(library: 0, segment: 1, offset: World.page - 4), offsets: [16])
        let other = try Rig.results([border], folder.appendingPathComponent("b"))
        for isSpoiled in [false, true] {
            try? FileManager.default.removeItem(at: new)
            let world = World(slide: 1)
            world.lay(border, to: world.place(0))
            if isSpoiled { world.target.spoil(page: world.data[0] + World.page) }
            let end = Rig.check(other.results, world.ground(), PointerCheckWish(.address(world.place(0))), to: new).run()
            XCTAssertEqual(Rig.done(end)?.kept, isSpoiled ? 0 : 1)
        }
    }

    // MARK: Filters

    func testEachFilterAndTheReverse() throws {
        let paths = (0..<40).map { Rig.path($0) }, old = try Rig.results(paths, folder), world = World(slide: 4)
        let kinds = laid(paths, world, [5, 5, 5, 5]), readable = paths.indices.filter { kinds[$0] < 5 }
        func kept(_ change: (inout PointerCheckWish) -> Void) throws -> [Int]? {
            var wish = PointerCheckWish(.readable)
            change(&wish)
            guard Rig.done(Rig.check(old.results, world.ground(), wish, to: new).run()) != nil else { return nil }
            defer { try? FileManager.default.removeItem(at: new) }
            return Rig.numbers(try PointerResults(opening: new))
        }
        XCTAssertEqual(try kept { _ in }, readable)
        XCTAssertEqual(try kept { $0.library = own }, readable.filter { $0 % 2 == 1 })
        XCTAssertEqual(try kept { $0.library = "/Users/example/other" }, [])
        XCTAssertEqual(try kept { $0.firstOffsets = [16 + 9 * 8, 24] }, [9].filter(readable.contains))
        XCTAssertEqual(try kept { $0.lastOffsets = [24, -8] }, readable.filter { paths[$0].offsets.count == 3 })
        // More than some paths have.
        XCTAssertEqual(try kept { $0.lastOffsets = [24, -8, 40, 0] }, readable.filter { paths[$0].offsets.count == 5 })
        XCTAssertEqual(try kept { $0.keepsBroken = true }, paths.indices.filter { kinds[$0] >= 5 })
        XCTAssertEqual(try kept { ($0.keepsBroken, $0.library) = (true, program) }, paths.indices.filter { kinds[$0] >= 5 && $0 % 2 == 0 })
    }

    func testAWishThatDoesNotHoldTogetherStartsNothing() throws {
        let old = try Rig.results([Rig.path(0)], folder), world = World()
        func stop(_ goal: PointerCheckGoal, _ change: (inout PointerCheckWish) -> Void = { _ in }) -> PointerCheckStop? {
            var wish = PointerCheckWish(goal)
            change(&wish)
            return Rig.stop(Rig.check(old.results, world.ground(), wish, to: new).run())
        }
        for type in ValueType.allCases {
            let isRight = type.size >= 4
            XCTAssertEqual(PointerCheckWish(try .near("5", as: type)).fault, isRight ? nil : .badValue, type.rawValue)
        }
        XCTAssertEqual(stop(try .near("5", as: .int8)), .badValue)
        XCTAssertEqual(stop(.address(1)) { $0.keepsBroken = true }, .brokenNeedsReadable)
        func move(_ distance: Int64, _ library: String? = nil) -> PointerCheckMove { .init(library: library ?? program, distance: distance) }
        for moves in [[move(0)], [move(4)], [move(1 << 20 + 8)], [move(.min)], [move(8), move(16)], [move(8, "/Users/example/other")]] {
            XCTAssertEqual(stop(.address(1)) { $0.moves = moves }, .badMove)
        }
        XCTAssertEqual(stop(.readable) { ($0.keepsBroken, $0.moves) = (true, [move(8)]) }, .badMove)
        XCTAssertEqual(try inFolder(), ["old.paths"])
        XCTAssertEqual(world.target.reads, 0)
        let words = ([.cancelled, .targetGone, .nameTaken, .needsProgram, .badValue, .brokenNeedsReadable, .badMove]
            + PointerMapFault.allCases.filter { $0 != .cancelled }.map { .file($0) }).map(PointerCheckWords.stop)
        XCTAssertEqual(Set(words).count, words.count)
    }

    // MARK: Libraries

    func testALibraryThatIsMissingOrAnotherVersionOrShorter() throws {
        let paths = (0..<40).map { Rig.path($0) }, old = try Rig.results(paths, folder)
        let world = World(slide: 6, uuid: World.newer), even = paths.indices.filter { $0 % 2 == 0 }, odd = paths.indices.filter { $0 % 2 == 1 }
        for path in paths { world.lay(path, to: world.place(0)) }
        func run(_ libraries: [PointerMapLibrary], _ goal: PointerCheckGoal, broken: Bool = false) throws -> (PointerCheckDone, PointerResults) {
            try? FileManager.default.removeItem(at: new)
            var wish = PointerCheckWish(goal)
            wish.keepsBroken = broken
            let end = Rig.check(old.results, .program(world.target, libraries: libraries), wish, to: new).run()
            return (try XCTUnwrap(Rig.done(end)), try PointerResults(opening: new))
        }
        let game = world.libraries[0], address = PointerCheckGoal.address(world.place(0))
        let (all, _) = try run(world.libraries, address)
        XCTAssertTrue(all.kept == 40 && all.missing.isEmpty && all.changed == [program])
        // Gone, and there twice.
        for libraries in [[game], world.libraries + [world.libraries[1]]] {
            let (done, results) = try run(libraries, address)
            XCTAssertEqual(Rig.numbers(results), even)
            XCTAssertTrue(done.missing == [own] && done.proposed.isEmpty)
            XCTAssertEqual(results.libraries.map(\.path), [program])
            // The old words about it, as nothing was moved.
            XCTAssertEqual(results.libraries.first?.uuid, PointerMapRig.program)
            // Among the broken ones they still have their library.
            let (_, broken) = try run(libraries, .readable, broken: true)
            XCTAssertEqual(Rig.numbers(broken), odd)
            XCTAssertEqual(broken.libraries.map(\.path), [own])
        }
        // The segment ends before some of the starts.
        let segments = game.segments.dropLast() + [PointerMapSegment(name: "__DATA", start: world.data[0], length: 80, access: .read)]
        let (_, short) = try run([.init(entry: game.entry, uuid: nil, isApple: false, segments: Array(segments))], address)
        XCTAssertEqual(Rig.numbers(short), [0, 2, 4, 6, 8])
    }

    func testAgainstASavedMap() throws {
        let paths = (0..<80).map { Rig.path($0) }, old = try Rig.results(paths, folder), world = World(slide: 7)
        let kinds = laid(paths, world, []), map = try world.map(folder)
        // Of two values for one place a map gives the lowest, so kind 6 can still lead there or not: it is left out.
        for (goal, wanted) in [(.address(world.place(0)), [0, 1]), (.readable, [0, 1, 2, 3, 4])] as [(PointerCheckGoal, Set<Int>)] {
            XCTAssertNotNil(Rig.done(Rig.check(old.results, .map(map), PointerCheckWish(goal), to: new).run()))
            let results = try PointerResults(opening: new)
            XCTAssertEqual(Rig.numbers(results).filter { kinds[$0] != 6 }, paths.indices.filter { wanted.contains(kinds[$0]) })
            let checked = try XCTUnwrap(results.checked)
            XCTAssertTrue(checked.isMap && checked.at == PointerMapRig.made && checked.program == map.program)
            try FileManager.default.removeItem(at: new)
        }
        let end = Rig.check(old.results, .map(map), PointerCheckWish(try .near("5", as: .int32)), to: new).run()
        XCTAssertEqual(Rig.stop(end), .needsProgram)
        XCTAssertEqual(try inFolder(), ["old.paths"])
    }

    // MARK: Moved starts

    /// 40 paths in the program, laid `distance(number)` further on; nil: not at all.
    private func moved(_ count: Int = 40, dataPages: UInt64 = 4, from: UInt64 = 0, _ distance: (Int) -> Int64?) throws
        -> (old: (file: URL, bytes: Data, results: PointerResults), world: World) {
        let paths = (0..<count).map { number in
            let path = Rig.path(number, in: 0)
            return PointerPath(start: PointerMapSpot(library: 0, segment: 1, offset: path.start.offset + from), offsets: path.offsets)
        }
        let world = World(slide: 5, dataPages: dataPages, uuid: World.newer)
        for (number, path) in paths.enumerated() {
            if let distance = distance(number) { world.lay(path, movedBy: distance, to: world.place(0)) }
        }
        return (try Rig.results(paths, folder), world)
    }

    func testAMoveOfTheStartsIsProposedAndUsedOnlyWhenTold() throws {
        for (distance, from) in [(0x1238, 0), (-0x808, 0x2000), (8, 0)] as [(Int64, UInt64)] {
            let what = "\(distance)", (old, world) = try moved(from: from) { $0 % 4 == 3 ? nil : distance }
            let wish = PointerCheckWish(.address(world.place(0)))
            let first = try XCTUnwrap(Rig.done(Rig.check(old.results, world.ground(), wish, to: new).run()), what)
            XCTAssertEqual(first.proposed, [PointerCheckMove(library: program, distance: distance, right: 30, tried: 40)], what)
            XCTAssertEqual(first.kept, 0, what)
            XCTAssertEqual(try PointerResults(opening: new).count, 0, what)

            var told = wish
            told.moves = first.proposed
            let second = new.deletingLastPathComponent().appendingPathComponent("second.paths")
            let used = try XCTUnwrap(Rig.done(Rig.check(old.results, world.ground(), told, to: second).run()), what)
            XCTAssertTrue(used.kept == 30 && used.proposed.isEmpty, what)
            let results = try PointerResults(opening: second), wanted = (0..<40).filter { $0 % 4 != 3 }
            XCTAssertEqual(Rig.numbers(results), wanted, what)
            // The new starts, told by the version that is there now.
            XCTAssertEqual(results.rows(0..<30).map { $0?.offset }, wanted.map { UInt64(Int64($0 * 8) + Int64(from) + distance) }, what)
            XCTAssertEqual(results.libraries.first?.uuid, World.newer, what)
            XCTAssertEqual(results.libraries.first?.segments.first?.distance, World.page, what)
            XCTAssertTrue(try Data(contentsOf: old.file) == old.bytes, what)

            // Its own result needs no move any more.
            XCTAssertTrue(told.again == wish, what)
            try FileManager.default.removeItem(at: new)
            let third = try XCTUnwrap(Rig.done(Rig.check(results, world.ground(), told.again, to: new).run()), what)
            XCTAssertTrue(third.kept == 30 && third.dropped == 0 && third.changed.isEmpty, what)
            for file in [new, second] { try FileManager.default.removeItem(at: file) }
        }
    }

    func testNoMoveIsProposedForAScatteredLotOrFewPathsOrTooFar() throws {
        func proposed(_ made: (old: (file: URL, bytes: Data, results: PointerResults), world: World)) throws -> [Int64]? {
            defer { try? FileManager.default.removeItem(at: new) }
            let wish = PointerCheckWish(.address(made.world.place(0)))
            return Rig.done(Rig.check(made.old.results, made.world.ground(), wish, to: new, piece: 1 << 14).run())?.proposed.map(\.distance)
        }
        XCTAssertEqual(try proposed(moved { 0x1000 + Int64($0) * 0x100 }), [])
        // Half of them is not most.
        XCTAssertEqual(try proposed(moved { $0 % 2 == 0 ? nil : 0x1238 }), [])
        XCTAssertEqual(try proposed(moved(19) { _ in 0x1238 }), [])
        XCTAssertEqual(try proposed(moved(20) { _ in 0x1238 }), [0x1238])
        XCTAssertEqual(try proposed(moved { _ in 0x123C }), [], "no multiple of 8")
        XCTAssertEqual(try proposed(moved(dataPages: 66) { _ in 1 << 20 }), [1 << 20])
        XCTAssertEqual(try proposed(moved(dataPages: 66) { _ in 1 << 20 + 8 }), [])
    }

    func testTheSampleOfMissedPathsStandsForAllOfThem() {
        var missed = PointerCheckMissed(libraries: 5000)
        for row in 0..<10_000 { missed.take(row, of: 3) }
        missed.take(1, of: 4999)
        let some = missed.some[3], every = some.every
        XCTAssertEqual(missed.some.count, 1024)
        XCTAssertEqual(some.count, 10_000)
        XCTAssertTrue((128...256).contains(some.rows.count), "\(some.rows.count)")
        XCTAssertEqual(some.rows, Array(stride(from: 0, to: 10_000, by: every)))
    }

    // MARK: The end

    func testCancelAndTheProgramsEndAtEachReadLeaveNothing() throws {
        let paths = (0..<16).map { Rig.path($0) }, old = try Rig.results(paths, folder)
        func made() -> World {
            let world = World(slide: 2)
            for path in paths { world.lay(path, to: world.place(0)) }
            return world
        }
        func check(_ world: World) -> PointerCheck { Rig.check(old.results, world.ground(), PointerCheckWish(.readable), to: new) }
        let clean = made()
        XCTAssertEqual(Rig.done(check(clean).run())?.kept, 16)
        try FileManager.default.removeItem(at: new)
        XCTAssertGreaterThan(clean.target.reads, 10)
        for read in 1...clean.target.reads {
            var world = made()
            let cancelled = check(world)
            world.target.onRead = { if $0 == read { cancelled.cancel() } }
            // After the last read only the file is left to do, and that sees it too.
            XCTAssertEqual(Rig.stop(cancelled.run()), .cancelled, "read \(read)")
            XCTAssertEqual(try inFolder(), ["old.paths"], "read \(read)")
            XCTAssertLessThanOrEqual(world.target.reads, read + 1)

            world = made()
            world.target.onRead = { [weak target = world.target] in if $0 == read { target?.end() } }
            XCTAssertEqual(Rig.stop(check(world).run()), .targetGone, "read \(read)")
            XCTAssertEqual(try inFolder(), ["old.paths"], "read \(read)")
        }
        let early = check(made())
        early.cancel()
        XCTAssertEqual(Rig.stop(early.run()), .cancelled)
        XCTAssertEqual(Rig.stop(early.run()), .file(.closed), "once")
        XCTAssertTrue(try Data(contentsOf: old.file) == old.bytes)
    }

    func testCancelWhileMovesAreTriedLeavesNothing() throws {
        let (old, world) = try moved { _ in 0x1238 }
        let check = Rig.check(old.results, world.ground(), PointerCheckWish(.address(world.place(0))), to: new), seen = Shared(false)
        world.target.onRead = { _ in
            guard check.progress.isTryingMoves else { return }
            seen.value = true
            check.cancel()
        }
        XCTAssertEqual(Rig.stop(check.run()), .cancelled)
        XCTAssertTrue(seen.value)
        XCTAssertEqual(try inFolder(), ["old.paths"])
    }

    func testAFailureOrCancelAtEachStepOfTheFileLeavesNothing() throws {
        let paths = (0..<40).map { Rig.path($0) }, old = try Rig.results(paths, folder), world = World(slide: 2)
        for path in paths { world.lay(path, to: world.place(0)) }
        let clean = PointerMapSteps(), wish = PointerCheckWish(.address(world.place(0)))
        XCTAssertNotNil(Rig.done(Rig.check(old.results, world.ground(), wish, to: new, calls: clean.calls).run()))
        let steps = clean.all
        XCTAssertGreaterThan(steps.count { $0 == .write }, 4)
        XCTAssertEqual(steps.suffix(3), [.sync, .clone, .rename])
        try FileManager.default.removeItem(at: new)
        for (step, kind) in steps.enumerated() {
            for code in [ENOSPC, EIO, nil] {
                let what = "step \(step), \(kind), \(code.map(String.init) ?? "cancel")", calls = PointerMapSteps()
                let check = Rig.check(old.results, world.ground(), wish, to: new, calls: calls.calls)
                calls.at(step, code: code) { if code == nil { check.cancel() } }
                let end = check.run()
                // Without a clone the bytes are copied; a cancel during the last step comes too late.
                if kind == .clone && code != nil || kind == .rename && code == nil {
                    XCTAssertEqual(Rig.done(end)?.kept, 40, what)
                    try FileManager.default.removeItem(at: new)
                } else {
                    XCTAssertEqual(Rig.stop(end), code == nil ? .cancelled : .file(code == ENOSPC ? .diskFull : .cannotWrite), what)
                }
                XCTAssertEqual(try inFolder(), ["old.paths"], what)
            }
        }
        // The limits, for a file and for the disk.
        for (limits, wanted) in [(.init(file: 1000, free: 0), .tooLarge), (.init(file: 10, free: 0), .tooLarge),
                                 (.init(free: .max), .diskFull)] as [(PointerResultsWriter.Limits, PointerMapFault)] {
            XCTAssertEqual(Rig.stop(Rig.check(old.results, world.ground(), wish, to: new, limits: limits).run()), .file(wanted))
            XCTAssertEqual(try inFolder(), ["old.paths"])
        }
        XCTAssertTrue(try Data(contentsOf: old.file) == old.bytes)
    }

    func testAFileThatIsThereIsNeverWrittenOver() throws {
        let paths = (0..<4).map { Rig.path($0) }, old = try Rig.results(paths, folder), world = World(slide: 2), other = Data("other".utf8)
        for path in paths { world.lay(path, to: world.place(0)) }
        let wish = PointerCheckWish(.address(world.place(0))), limits = PointerResultsWriter.Limits(free: 0)
        XCTAssertEqual(Rig.stop(PointerCheck(old.results, against: world.ground(), wish: wish, to: old.file, limits: limits).run()), .nameTaken)
        XCTAssertEqual(world.target.reads, 0)
        XCTAssertTrue(try Data(contentsOf: old.file) == old.bytes)
        // Another one takes the name meanwhile.
        world.target.onRead = { [new] in if $0 == 1 { try? other.write(to: new) } }
        XCTAssertEqual(Rig.stop(PointerCheck(old.results, against: world.ground(), wish: wish, to: new, limits: limits).run()), .file(.cannotWrite))
        XCTAssertEqual(try Data(contentsOf: new), other)
        XCTAssertEqual(try inFolder(), ["new.paths", "old.paths"])
    }

    func testADamagedRowEndsTheCheck() throws {
        let old = try Rig.results((0..<40).map { Rig.path($0) }, folder)
        var bytes = old.bytes
        bytes[PointerMapHead.size + 8] ^= 1
        let file = folder.appendingPathComponent("paths/bad.paths")
        try bytes.write(to: file)
        let end = Rig.check(try PointerResults(opening: file), World().ground(), PointerCheckWish(.readable), to: new).run()
        XCTAssertEqual(Rig.stop(end), .file(.damaged))
        XCTAssertEqual(try inFolder(), ["bad.paths", "old.paths"])
    }

    // MARK: Again

    func testItHasSettledAfterThreeRunsWithoutALoss() throws {
        let paths = (0..<8).map { Rig.path($0) }, world = World(slide: 2), wish = PointerCheckWish(.address(world.place(0)))
        for path in paths.dropLast(2) { world.lay(path, to: world.place(0)) }
        var results = try Rig.results(paths, folder).results, runs: [PointerCheckDone] = [], settled: [Bool] = []
        for number in 0..<5 {
            let file = folder.appendingPathComponent("paths/\(number).paths")
            // The first of all is lost before the third run.
            if number == 2 { world.put(0, at: world.data[0]) }
            runs.append(try XCTUnwrap(Rig.done(Rig.check(results, world.ground(), wish.again, to: file).run())))
            settled.append(PointerCheckDone.isSettled(runs))
            results = try PointerResults(opening: file)
        }
        XCTAssertEqual(runs.map(\.dropped), [2, 0, 1, 0, 0])
        XCTAssertEqual(settled, [false, false, false, false, false])
        runs.append(try XCTUnwrap(Rig.done(Rig.check(results, world.ground(), wish.again, to: new).run())))
        XCTAssertTrue(PointerCheckDone.isSettled(runs))
        XCTAssertFalse(PointerCheckDone.isSettled([]))
    }

    // MARK: Measured, not judged

    private static func footprint() -> UInt64 {
        var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    /// 100,000 paths, or a million where heavy rows run. Every fourth leads there; the steps lie far from one another.
    func testHowLongAMillionPathsTake() throws {
        let count = ProcessInfo.processInfo.environment["PROSPER_HEAVY_TESTS"] == "1" ? 1_000_000 : 100_000, chains = 20_000
        let world = World(slide: 1, dataPages: 12, heapPages: 800, stride: 7919)
        func path(_ number: Int, last: Int64) -> PointerPath {
            PointerPath(start: PointerMapSpot(library: 0, segment: 1, offset: UInt64(number % chains) * 8), offsets: [16, 24, -8, 40, last])
        }
        for number in 0..<chains { world.lay(path(number, last: 0), to: world.place(0)) }
        let made = try Rig.results((0..<count).map { path($0, last: $0 % 4 == 0 ? 0 : 8) }, folder, dataPages: 12), clock = ContinuousClock()
        let check = PointerCheck(made.results, against: world.ground(), wish: PointerCheckWish(.address(world.place(0))), to: new, limits: .init(free: 0))
        let before = Self.footprint(), most = Shared(before)
        world.target.onRead = { if $0 % 64 == 0 { most.value = max(most.value, Self.footprint()) } }
        var end: PointerCheckEnd?
        let took = clock.measure { end = check.run() }
        XCTAssertEqual(end.flatMap(Rig.done)?.kept, count / 4)
        print("PATHS CHECKED \(count) in \(took), \(world.target.reads) reads, at most \((most.value - before) >> 10) KB more memory")
    }
}
