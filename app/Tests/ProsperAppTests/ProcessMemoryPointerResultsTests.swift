import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3193: the file of found paths is written, read and led back to a map. Made-up paths only.
final class ProcessMemoryPointerResultsTests: XCTestCase {
    private typealias Rig = PointerResultsRig
    private var folder = URL(fileURLWithPath: "/")
    private var file = URL(fileURLWithPath: "/")

    override func setUp() {
        folder = tempDir("results")
        file = folder.appendingPathComponent("paths/a.paths")
    }

    // MARK: Written and read

    func testEveryFieldComesBackForEachDepthAndEachEnd() throws {
        let map = try Rig.map(folder)
        for (depth, end) in [(1, .done), (5, .cancelled), (10, .limit), (5, .stopped), (1, .disk)] as [(Int, PointerResultsEnd)] {
            let what = "depth \(depth), \(end)", paths = Rig.paths(1000, depth: depth, seed: UInt64(depth))
            let writer = try Rig.writer(file, map, depth: depth)
            var at = 0
            for piece in [0, 1, 700, 3, 296] {
                XCTAssertTrue(try writer.add(Array(paths[at..<at + piece])), what)
                at += piece
                XCTAssertEqual(writer.count, at, what)
            }
            XCTAssertEqual(try writer.finish(end), end, what)

            let results = try PointerResults(opening: file)
            try results.check()
            XCTAssertTrue(Rig.told(results) == paths.map { Rig.told($0) }, what)
            XCTAssertEqual(results.mapMade, PointerMapRig.made, what)
            XCTAssertEqual(results.program, PointerMapRig.program, what)
            XCTAssertEqual(results.target, Rig.target, what)
            XCTAssertTrue(results.settings == Rig.settings(depth), what)
            XCTAssertEqual(results.end, end, what)
            XCTAssertEqual(results.count, paths.count, what)
            XCTAssertEqual(results.size, try Data(contentsOf: file).count, what)
            // Without a page's worth of settings and libraries, that is.
            let rows = PointerResults.size(ofPaths: 1000, depth: depth)
            XCTAssertEqual(rows, UInt64(256 + 1000 * (16 + 8 * depth)), what)
            XCTAssertTrue((rows..<rows + 2000).contains(UInt64(results.size)), what)
            // The third library has no segments, so nothing starts there.
            XCTAssertEqual(Set(results.libraries.map(\.path)), Set([0, 1, 3].map { Rig.libraries[$0].entry.path }), what)
            for library in results.libraries {
                let source = try XCTUnwrap(Rig.libraries.first { $0.entry.path == library.path })
                XCTAssertTrue(library.name == source.entry.name && library.uuid == source.uuid && library.isApple == source.isApple
                    && library.isProgram == source.entry.isProgram, what)
                XCTAssertEqual(library.segments.count, source.segments.count { $0.length > 0 }, what)
            }
            XCTAssertTrue(results.row(-1) == nil && results.row(1000) == nil && results.row(999) != nil, what)
            XCTAssertTrue(results.rows(-5..<3) == results.rows(0..<3) && results.rows(998..<2000).count == 2, what)
            XCTAssertTrue(results.rows(2000..<3000).isEmpty, what)
        }
        XCTAssertEqual(PointerResults.size(ofPaths: 1_000_000, depth: 5), 56_000_256)
        XCTAssertEqual(PointerResults.size(ofPaths: .max, depth: 5), .max)
        XCTAssertEqual(PointerResults.size(ofPaths: 1, depth: 11), .max)
        XCTAssertEqual([.done, .cancelled, .limit, .stopped].map(PointerResultsEnd.init), [.done, .cancelled, .limit, .stopped])
    }

    func testOnlyWhatOccursAsAStartIsInTheTableAndNoPathsAreAFileToo() throws {
        let map = try Rig.map(folder)
        try Rig.write([], to: file, map)
        var results = try PointerResults(opening: file)
        try results.check()
        XCTAssertTrue(results.count == 0 && results.libraries.isEmpty && results.rows(0..<5).isEmpty && results.row(0) == nil)
        try Rig.write([PointerPath(start: .init(library: 3, segment: 2, offset: 0x1FFF), offsets: [-8])], to: file, map)
        results = try PointerResults(opening: file)
        XCTAssertTrue(results.libraries.map(\.name) == ["libTwice.dylib"])
        XCTAssertTrue(results.libraries.first?.segments == [PointerResultsSegment(name: "__DATA", before: 1, distance: 0x4000)])
    }

    /// #3258: with it a list can say "Game+0x1010" without the map.
    func testWhereASegmentBeginsInItsLibraryAndTheSizeToTheByte() throws {
        let map = try Rig.map(folder)
        // Two segments of the program, the last segment there is, and two of one name.
        let starts: [(library: Int, segment: Int, offset: UInt64, distance: UInt64)] = [
            (0, 1, 0x10, 0x1010), (0, 3, 0, 0x4_0000), (1, 2, 0xFF, .max - 0x2_0000), (3, 2, 0x1FFF, 0x5FFF), (3, 0, 7, 7),
        ]
        let paths = starts.map { PointerPath(start: .init(library: $0.library, segment: $0.segment, offset: $0.offset), offsets: [8]) }
        let bytes = try Rig.write(paths, to: file, map), results = try PointerResults(opening: file)
        try results.check()
        XCTAssertTrue(results.libraries.map(\.segments) == [
            [PointerResultsSegment(name: "__DATA", distance: 0x1000), PointerResultsSegment(name: "__LINKEDIT", distance: 0x4_0000)],
            [PointerResultsSegment(name: "", distance: .max - 0x2_00FF)],
            [PointerResultsSegment(name: "__DATA", before: 1, distance: 0x4000), PointerResultsSegment(name: "__DATA", distance: 0)],
        ])
        XCTAssertEqual(results.rows(0..<paths.count).map { $0.flatMap(results.distance) }, starts.map { $0.distance })
        for (library, segment) in [(-1, 0), (3, 0), (0, -1), (0, 2)] {
            XCTAssertNil(results.distance(of: PointerResultsPath(library: library, segment: segment, offset: 0, offsets: [0])))
        }

        let settings = try PointerResultsTables.encoded(Rig.settings(5)).count, rows = Int(PointerResults.size(ofPaths: 5, depth: 5))
        let tables = results.libraries.reduce(0) { $1.segments.reduce($0 + $1.size) { $0 + $1.size } }
        XCTAssertEqual(bytes.count, rows + settings + Int(tables))
        for (limit, fit) in [(bytes.count, 5), (bytes.count - 1, 4)] {
            let writer = try Rig.writer(file, map, limit: UInt64(limit))
            XCTAssertEqual(try writer.add(paths), fit == 5)
            XCTAssertEqual(writer.count, fit)
            try writer.finish(.done)
            XCTAssertLessThanOrEqual(try Data(contentsOf: file).count, limit)
        }
        // The lowest byte first, behind all else of its segment.
        XCTAssertEqual(Array(try Rig.write(Array(paths[..<1]), to: file, map).suffix(8)), [0, 0x10, 0, 0, 0, 0, 0, 0])
    }

    func testASegmentBeforeItsLibraryIsAFault() throws {
        let map = try Rig.map(folder, [PointerMapLibrary(
            entry: .init(name: "libLate.dylib", path: "/Users/example/libLate.dylib", start: 0x2000, size: 0x1000), uuid: nil, isApple: false,
            segments: [.init(name: "__EARLY", start: 0x1FFF, length: 0x1000, access: .read),
                       .init(name: "__TEXT", start: 0x2000, length: 0x1000, access: .read)])])
        let paths = [0, 1].map { PointerPath(start: .init(library: 0, segment: $0, offset: 1), offsets: [8]) }
        let writer = try Rig.writer(file, map)
        XCTAssertTrue(try writer.add([paths[1]]))
        XCTAssertEqual(PointerMapRig.fault { try writer.add([paths[0]]) }, .notWhole)
        XCTAssertEqual(PointerMapRig.fault { try writer.finish(.done) }, .notWhole)
        XCTAssertEqual(try PointerMapRig.inFolder(file), [])
    }

    func testEightThreadsAtOnceGiveTheSamePaths() throws {
        let map = try Rig.map(folder), paths = Rig.paths(20_000, depth: 5, seed: 8), writer = try Rig.writer(file, map)
        let faults = LiveCount()
        DispatchQueue.concurrentPerform(iterations: 8) { thread in
            for start in stride(from: thread * 100, to: paths.count, by: 800) {
                do { try writer.add(Array(paths[start..<start + 100])) } catch { faults.add() }
            }
        }
        XCTAssertEqual(faults.peak, 0)
        try writer.finish(.done)
        let results = try PointerResults(opening: file)
        try results.check()
        func counted(_ all: [Rig.Told?]) -> [Rig.Told?: Int] { Dictionary(all.map { ($0, 1) }, uniquingKeysWith: +) }
        XCTAssertTrue(counted(Rig.told(results)) == counted(paths.map { Rig.told($0) }))
    }

    // MARK: Limits

    /// The file may be exactly as large as the limit, and exactly as large as what the disk has over what stays free.
    func testAtALimitTheFileHoldsAsManyAsFitAndSaysSo() throws {
        let map = try Rig.map(folder), paths = Rig.paths(40, depth: 5, seed: 9)
        let sizes = try (0...paths.count).map { UInt64(try Rig.write(Array(paths[..<$0]), to: file, map).count) }
        let least = try XCTUnwrap(sizes.first), most = try XCTUnwrap(sizes.last)
        for isDisk in [false, true] {
            for limit in Array(stride(from: least, to: most, by: 13)) + [most - 1, most, most + 1] {
                let what = "\(isDisk ? "disk" : "file"), \(limit) of \(most)", fit = sizes.lastIndex { $0 <= limit } ?? 0
                let written = LiveCount(), asked = LiveCount()
                var calls = PointerMapSteps().calls
                let write = calls.file.write
                calls.file.write = { for _ in 0..<$2 { written.add() }; return write($0, $1, $2, $3) }
                calls.free = { _ in asked.add(); return 1 << 40 + limit - UInt64(written.peak) }
                // Seven rows a block.
                let writer = try Rig.writer(file, map, limit: isDisk ? .max : limit, free: isDisk ? 1 << 40 : 0, block: 400, calls: calls)
                XCTAssertEqual(try writer.add(paths), fit == paths.count, what)
                XCTAssertEqual(writer.count, fit, what)
                if fit < paths.count { XCTAssertFalse(try writer.add([paths[0]]), what) }
                XCTAssertEqual(try writer.finish(.cancelled), fit < paths.count ? .disk : .cancelled, what)
                XCTAssertLessThanOrEqual(asked.peak, 2 + paths.count / 7, "not for each path")
                let results = try PointerResults(opening: file)
                XCTAssertEqual(results.end, fit < paths.count ? .disk : .cancelled, what)
                XCTAssertTrue(Rig.told(results) == paths.prefix(fit).map { Rig.told($0) }, what)
                XCTAssertEqual(UInt64(results.size), sizes[fit], what)
            }
        }
        // Somebody else takes the room: seen when the next block begins.
        let asked = LiveCount()
        var calls = PointerMapSteps().calls
        calls.free = { _ in asked.add(); return asked.peak < 4 ? 1 << 40 : 999 }
        let writer = try Rig.writer(file, map, free: 1000, block: 400, calls: calls)
        XCTAssertFalse(try writer.add(paths))
        XCTAssertEqual(try writer.finish(.done), .disk)
        XCTAssertTrue(Rig.told(try PointerResults(opening: file)) == paths.prefix(14).map { Rig.told($0) })
    }

    func testWithoutRoomForAnyFileNoneIsBegunAndTheOldOneStays() throws {
        let map = try Rig.map(folder), old = try Rig.write(Rig.paths(3, depth: 5, seed: 10), to: file, map)
        let least = UInt64(try Rig.write([], to: folder.appendingPathComponent("b/b.paths"), map).count)
        for (limit, free, wanted) in [(least - 1, 1 << 40, .tooLarge), (1 << 30, 1000 + least - 1, .diskFull), (1 << 30, 0, .diskFull),
                                      (least, 1000 + least, nil)] as [(UInt64, UInt64, PointerMapFault?)] {
            var calls = PointerMapSteps().calls
            calls.free = { _ in free }
            XCTAssertEqual(PointerMapRig.fault { _ = try Rig.writer(file, map, limit: limit, free: 1000, calls: calls) }, wanted)
            XCTAssertTrue([UInt8](try Data(contentsOf: file)) == old)
            XCTAssertEqual(try PointerMapRig.inFolder(file), ["a.paths"])
        }
    }

    // MARK: Faults

    func testAPathThatDoesNotFitIsAFaultAndNeverARow() throws {
        let map = try Rig.map(folder), old = try Rig.write(Rig.paths(3, depth: 5, seed: 11), to: file, map)
        let good = Rig.paths(20, depth: 5, seed: 12)
        let rows: [(String, Int, Int, UInt64, Int)] = [
            ("too deep", 0, 0, 0, 6), ("no steps", 0, 0, 0, 0), ("no such library", 4, 0, 0, 1), ("library -1", -1, 0, 0, 1),
            ("no such segment", 0, 4, 0, 1), ("segment -1", 0, -1, 0, 1), ("a library without segments", 2, 0, 0, 1),
            ("behind the segment", 0, 0, 0x1000, 1), ("an empty segment", 0, 2, 0, 1),
        ]
        for (what, library, segment, offset, steps) in rows {
            let bad = PointerPath(start: .init(library: library, segment: segment, offset: offset), offsets: .init(repeating: 8, count: steps))
            let writer = try Rig.writer(file, map, block: 400)
            try writer.add(good)
            XCTAssertEqual(PointerMapRig.fault { try writer.add([good[0], bad, good[1]]) }, .notWhole, what)
            XCTAssertEqual(try PointerMapRig.inFolder(file), ["a.paths"], what)
            // Whatever comes then.
            writer.discard()
            XCTAssertEqual(PointerMapRig.fault { try writer.add(good) }, .notWhole, what)
            XCTAssertEqual(PointerMapRig.fault { try writer.finish(.done) }, .notWhole, what)
            XCTAssertTrue([UInt8](try Data(contentsOf: file)) == old, what)
        }
        for depth in [0, 11, .max, .min] {
            XCTAssertEqual(PointerMapRig.fault { _ = try Rig.writer(file, map, depth: depth) }, .notWhole, "depth \(depth)")
        }
    }

    func testAFailedCallOrADiscardAtEachStepLeavesTheOldFileAndNothingElse() throws {
        let map = try Rig.map(folder), paths = Rig.paths(30, depth: 5, seed: 13)
        let old = try Rig.write(Rig.paths(3, depth: 5, seed: 14), to: file, map), clean = PointerMapSteps()
        let other = folder.appendingPathComponent("b/b.paths"), first = try Rig.writer(other, map, block: 400, calls: clean.calls)
        try first.add(paths)
        try first.finish(.done)
        let new = [UInt8](try Data(contentsOf: other)), steps = clean.all
        // Four blocks, the rest, the tables, the head.
        XCTAssertEqual(steps, [PointerMapSteps.Kind](repeating: .write, count: 7) + [.sync, .clone, .rename])
        for (step, kind) in steps.enumerated() {
            for code in [ENOSPC, EIO, nil] {
                let what = "step \(step), \(kind), \(code.map(String.init) ?? "discard")"
                let calls = PointerMapSteps(), writer = try Rig.writer(file, map, block: 400, calls: calls.calls)
                calls.at(step, code: code) { if code == nil { writer.discard() } }
                let fault = PointerMapRig.fault {
                    try writer.add(paths)
                    try writer.finish(.done)
                }
                // Without a clone the bytes are copied; a discard during the last step comes too late.
                let isDone = kind == .clone && code != nil || kind == .rename && code == nil
                XCTAssertEqual(fault, isDone ? nil : code == nil ? .cancelled : code == ENOSPC ? .diskFull : .cannotWrite, what)
                XCTAssertTrue([UInt8](try Data(contentsOf: file)) == (isDone ? new : old), what)
                XCTAssertEqual(try PointerMapRig.inFolder(file), ["a.paths"], what)
                XCTAssertEqual(PointerMapRig.fault { try writer.add([]) }, isDone ? .closed : fault, what)
                XCTAssertEqual(PointerMapRig.fault { try writer.finish(.done) }, isDone ? .closed : fault, what)
                if isDone { try Data(old).write(to: file) }
            }
        }
        // A disk that keeps something else than it was given.
        for step in 0..<7 {
            let at = LiveCount()
            var calls = PointerMapSteps().calls
            calls.file.write = { descriptor, bytes, count, place in
                at.add()
                guard at.peak == step + 1 else { return pwrite(descriptor, bytes, count, place) }
                var other = [UInt8](UnsafeRawBufferPointer(start: bytes, count: count))
                other[count / 2] ^= 1
                return pwrite(descriptor, other, count, place)
            }
            let writer = try Rig.writer(file, map, block: 400, calls: calls)
            try writer.add(paths)
            XCTAssertEqual(PointerMapRig.fault { try writer.finish(.done) }, .cannotWrite, "write \(step)")
            XCTAssertTrue([UInt8](try Data(contentsOf: file)) == old)
            XCTAssertEqual(try PointerMapRig.inFolder(file), ["a.paths"])
        }
    }

    func testTheEndBetweenCalls() throws {
        let map = try Rig.map(folder), paths = Rig.paths(20, depth: 5, seed: 15)
        var writer: PointerResultsWriter? = try Rig.writer(file, map, block: 400)
        try writer?.add(paths)
        XCTAssertEqual(try PointerMapRig.inFolder(file).count, 1)
        writer = nil
        XCTAssertEqual(try PointerMapRig.inFolder(file), [], "let go")

        let thrown = try Rig.writer(file, map)
        try thrown.add(paths)
        thrown.discard()
        XCTAssertEqual(try PointerMapRig.inFolder(file), [], "at once, not at the next call")
        XCTAssertEqual(PointerMapRig.fault { try thrown.finish(.done) }, .cancelled)

        // While another call has the lock: in the last write of an `add`, which then ends well.
        let steps = PointerMapSteps(), busy = try Rig.writer(file, map, block: 400, calls: steps.calls)
        steps.at(0) { busy.discard() }
        XCTAssertNil(PointerMapRig.fault { try busy.add(Array(paths[..<7])) })
        XCTAssertEqual(try PointerMapRig.inFolder(file), [], "by the call that was at work")
        XCTAssertEqual(PointerMapRig.fault { try busy.add([]) }, .cancelled)

        let last = try Rig.writer(file, map)
        try last.add(paths)
        try last.finish(.cancelled)
        last.discard()
        XCTAssertEqual(PointerMapRig.fault { try last.add(paths) }, .closed)
        XCTAssertEqual(PointerMapRig.fault { try last.finish(.done) }, .closed)
        XCTAssertEqual(try PointerMapRig.inFolder(file), ["a.paths"])
        XCTAssertEqual(try PointerResults(opening: file).count, 20)
    }

    /// #3258: `discard` finds the lock taken and leaves; whoever has it lets the file go.
    func testAStopWhileTheCountIsReadLetsTheFileGo() throws {
        let map = try Rig.map(folder), paths = Rig.paths(20, depth: 5, seed: 18), writer = try Rig.writer(file, map)
        try writer.add(paths)
        XCTAssertEqual(try PointerMapRig.inFolder(file).count, 1)
        XCTAssertEqual(writer.counted { writer.discard() }, 20)
        XCTAssertEqual(try PointerMapRig.inFolder(file), [], "at once, not at the next call")
        XCTAssertEqual(PointerMapRig.fault { try writer.finish(.done) }, .cancelled)

        // Too late: the file has its name.
        let done = try Rig.writer(file, map)
        try done.add(paths)
        try done.finish(.done)
        XCTAssertEqual(done.counted { done.discard() }, 20)
        XCTAssertEqual(try PointerMapRig.inFolder(file), ["a.paths"])
        XCTAssertEqual(PointerMapRig.fault { try done.finish(.done) }, .closed)
    }

    // MARK: The folder

    func testTheFolderIsForThisPersonOnlyAndACrashIsTidiedUp() throws {
        let map = try Rig.map(folder), own = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let rights = { (path: String) in (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]) as? Int }
        let isLeftOut = { (path: String) in getxattr(path, "com.apple.metadata:com_apple_backup_excludeItem", nil, 0, 0, 0) > 0 }
        var writer: PointerResultsWriter? = try Rig.writer(file, map)
        XCTAssertEqual(rights(own.path), 0o700)
        XCTAssertTrue(isLeftOut(own.path))
        let name = try XCTUnwrap(PointerMapRig.inFolder(file).first), passing = own.appendingPathComponent(name)
        XCTAssertEqual(rights(passing.path), 0o600)
        XCTAssertTrue(isLeftOut(passing.path))
        let later = Date(timeIntervalSinceNow: 120)
        try PointerMapPassing.prepare(own, now: later)
        XCTAssertEqual(try PointerMapRig.inFolder(file), [name], "somebody is at work on it")
        writer = nil
        XCTAssertNil(writer)
        try Data([1]).write(to: passing)
        try Data([1]).write(to: own.appendingPathComponent("notes"))
        try PointerMapPassing.prepare(own, now: later)
        XCTAssertEqual(try PointerMapRig.inFolder(file), ["notes"])

        let link = folder.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: own)
        XCTAssertEqual(PointerMapRig.fault { _ = try Rig.writer(link.appendingPathComponent("a.paths"), map) }, .folder)
    }

    // MARK: Back to a map

    func testTheWayBackToThisMapAndToAnother() throws {
        let map = try Rig.map(folder), paths = Rig.paths(500, depth: 5, seed: 16), libraries = Rig.libraries
        try Rig.write(paths, to: file, map)
        let results = try PointerResults(opening: file), same = results.match(map)
        XCTAssertTrue(same.missing.isEmpty && same.changed.isEmpty)
        XCTAssertTrue(results.rows(0..<500).map { $0.flatMap(same.path) } == paths)

        func with(_ library: PointerMapLibrary, uuid: UUID?, _ segments: [PointerMapSegment]) -> PointerMapLibrary {
            PointerMapLibrary(entry: library.entry, uuid: uuid, isApple: library.isApple, segments: segments)
        }
        let game = libraries[0], twice = libraries[3], weird = libraries[1]
        // Another order; the program is another version and has lost its __DATA; the last has only one __DATA; one is not there.
        let second = [with(twice, uuid: twice.uuid, Array(twice.segments[..<2].reversed())), libraries[2],
                      with(game, uuid: UUID(), game.segments.reversed().filter { $0.name != "__DATA" })]
        // There twice: nobody can tell which.
        let double = PointerMapLibrary(entry: .init(name: "", path: game.entry.path, start: 0, size: 0), uuid: game.uuid, isApple: false,
                                       segments: game.segments)
        let third = [game, double, with(weird, uuid: UUID(), weird.segments), with(twice, uuid: nil, twice.segments)]
        for (others, missing, changed) in [(second, [weird], [game]), (third, [game], [weird, twice]), ([], [game, weird, twice], [])]
            as [([PointerMapLibrary], [PointerMapLibrary], [PointerMapLibrary])] {
            let match = results.match(try Rig.map(folder, others))
            func names(_ numbers: [Int]) -> Set<String> { Set(numbers.map { results.libraries[$0].path }) }
            XCTAssertEqual(names(match.missing), Set(missing.map(\.entry.path)))
            XCTAssertEqual(names(match.changed), Set(changed.map(\.entry.path)))
            var wrong = 0, found = 0
            for number in 0..<results.count {
                let told = Rig.told(paths[number]), back = results.row(number).flatMap(match.path)
                let isThere = !missing.contains { $0.entry.path == told.library } && others.contains { library in
                    library.entry.path == told.library && library.segments.count { $0.name == told.segment } > told.before
                }
                if let back { found += 1; if Rig.told(back, others) != told { wrong += 1 } }
                if (back != nil) != isThere { wrong += 1 }
            }
            XCTAssertEqual(wrong, 0)
            XCTAssertEqual(found > 0, !others.isEmpty)
        }
        for (library, segment) in [(-1, 0), (3, 0), (0, -1), (0, 9)] {
            XCTAssertTrue(same.path(PointerResultsPath(library: library, segment: segment, offset: 0, offsets: [0])) == nil)
        }
    }

    /// #3258: a new version of a program moves its segments. The second __DATA now begins elsewhere, and the first where the
    /// second was.
    func testASegmentThatMovedIsStillFound() throws {
        let starts = [(0, 1), (3, 0), (3, 2)]
        let paths = starts.map { PointerPath(start: .init(library: $0.0, segment: $0.1, offset: 0x20), offsets: [8]) }
        try Rig.write(paths, to: file, try Rig.map(folder))
        let results = try PointerResults(opening: file)
        func moved(_ library: PointerMapLibrary, by distance: UInt64) -> PointerMapLibrary {
            PointerMapLibrary(entry: library.entry, uuid: library.uuid, isApple: library.isApple, segments: library.segments.map {
                .init(name: $0.name, start: $0.start + distance, length: $0.length, access: $0.access)
            })
        }
        let map = try Rig.map(folder, [moved(Rig.libraries[0], by: 0x10_0000), Rig.libraries[1], Rig.libraries[2],
                                       moved(Rig.libraries[3], by: 0x4000)])
        let match = results.match(map), found = results.rows(0..<paths.count).map { $0.flatMap(match.path) }
        XCTAssertTrue(match.missing.isEmpty && match.changed.isEmpty)
        XCTAssertTrue(found == paths)
        XCTAssertEqual(found.map { $0.flatMap { map.address(of: $0.start) } }, [0x11_1020, 0x9_4020, 0x9_8020])
    }

    // MARK: Measured, not judged

    func testHowLongAMillionPathsTake() throws {
        guard ProcessInfo.processInfo.environment["PROSPER_HEAVY_TESTS"] == "1" else { throw XCTSkip("heavy only") }
        let map = try Rig.map(folder), paths = Rig.paths(1_000_000, depth: 5, seed: 17), clock = ContinuousClock()
        let writer = try PointerResultsWriter(file: file, map: map, target: 0, settings: Rig.settings(5))
        let added = try clock.measure { for at in stride(from: 0, to: paths.count, by: 1000) { try writer.add(Array(paths[at..<at + 1000])) } }
        let finished = try clock.measure { try writer.finish(.done) }
        var results: PointerResults?
        let opened = try clock.measure { results = try PointerResults(opening: file) }
        var steps = 0
        let read = clock.measure { for row in 0..<paths.count { steps += results?.row(row)?.offsets.count ?? 0 } }
        let page = clock.measure { steps += results?.rows(500_000..<500_100).count ?? 0 }
        let checked = try clock.measure { try results?.check() }
        print("PATHS 1,000,000, \(results?.size ?? 0) bytes: added in \(added), finished in \(finished) (its check in it), "
            + "opened in \(opened), read in \(read), 100 rows in \(page), checked in \(checked); \(steps)")
    }
}
