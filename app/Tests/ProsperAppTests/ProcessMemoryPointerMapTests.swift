import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3186: a pointer map is written, opened and asked. Made-up maps only.
final class ProcessMemoryPointerMapTests: XCTestCase {
    private func file(_ label: String = #function) -> URL { tempDir(label).appendingPathComponent("maps/a.map") }

    // MARK: Against a slow and simple answer

    func testManyPiecesFromSeveralThreadsGiveTheAnswersOfASlowSearch() throws {
        let file = file()
        var random = PointerMapSeed(state: 3186)
        let some = PointerMapRig.pairs(200_000, seed: 1)
        // One in ten twice, far from the first one.
        let pairs = some + stride(from: 0, to: some.count, by: 10).map { some[$0] }
        var pieces: [[PointerPair]] = [], at = 0
        while at < pairs.count {
            let end = min(pairs.count, at + 1 + Int(random.next() % 5000))
            pieces.append(Array(pairs[at..<end]))
            at = end
        }
        pieces.shuffle(using: &random)

        let limit = 1 << 18, writer = try PointerMapRig.writer(file, memory: limit), faults = LiveCount(), given = pieces
        DispatchQueue.concurrentPerform(iterations: given.count) { index in
            do { try writer.add(given[index]) } catch { faults.add() }
        }
        XCTAssertEqual(faults.peak, 0)
        XCTAssertGreaterThan(writer.runs, limit / 16_384, "more runs than can be merged at once")
        let count = try writer.finish(libraries: PointerMapRig.libraries, regions: PointerMapRig.regions, names: PointerMapRig.names)
        XCTAssertLessThanOrEqual(writer.memory.peak, limit)
        XCTAssertGreaterThan(writer.memory.peak, limit / 2)
        XCTAssertEqual(writer.memory.now, 0)

        let map = try PointerMap(opening: file), wanted = Set(pairs)
        try map.check()
        XCTAssertEqual(count, wanted.count)
        XCTAssertEqual(map.count, wanted.count)
        let sorted = wanted.sorted { ($0.value, $0.place) < ($1.value, $1.place) }
        XCTAssertTrue(Array(map.pairs(pointingInto: 0 ... .max)) == sorted, "every pair, in order")

        for round in 0..<40 {
            let address = round < 4 ? [0, .max, 1, .max - 1][round] : sorted[Int(random.next() % UInt64(sorted.count))].value
            let range = PointerMap.range(around: address, below: random.next() % 0x4_0000, above: random.next() % 0x800)
            let found = map.pairs(pointingInto: range), slow = sorted.filter { range.contains($0.value) }
            XCTAssertTrue(Array(found) == slow, "round \(round)")
            XCTAssertTrue(Array(found.reversed().prefix(5)) == slow.suffix(5).reversed(), "round \(round), nearest first")
        }
        var values: [UInt64: UInt64] = [:]
        for pair in wanted { values[pair.place] = min(values[pair.place] ?? .max, pair.value) }
        for _ in 0..<3000 {
            let place = random.next() % 2 == 0 ? sorted[Int(random.next() % UInt64(sorted.count))].place : random.next() % 0x3_0000
            XCTAssertEqual(map.value(at: place), values[place])
        }
        XCTAssertEqual(map.value(at: .max), 0)
        XCTAssertEqual(map.value(at: 0), values[0], "the lowest of several")
    }

    func testARangeIsCutAtBothEnds() {
        for (address, below, above, wanted) in [(5, 5, 0, 0...5), (5, 6, 0, 0...5), (.max, 0, 1, .max ... .max),
                                                (.max - 1, 1, 1, .max - 2 ... .max), (.max - 1, 0, .max, .max - 1 ... .max),
                                                (0, .max, .max, 0 ... .max)] as [(UInt64, UInt64, UInt64, ClosedRange<UInt64>)] {
            XCTAssertEqual(PointerMap.range(around: address, below: below, above: above), wanted)
        }
    }

    func testTheOtherPartsComeBackAndPlacesAreFound() throws {
        let file = file()
        try PointerMapRig.write([], to: file)
        let map = try PointerMap(opening: file)
        try map.check()
        XCTAssertTrue(map.pairs(pointingInto: 0 ... .max).isEmpty)
        XCTAssertNil(map.value(at: 0))
        XCTAssertTrue(map.libraries == PointerMapRig.libraries)
        XCTAssertTrue(map.names == PointerMapRig.names)
        XCTAssertTrue(map.regions == PointerMapRig.regions.sorted { $0.start < $1.start })
        XCTAssertEqual(map.made, PointerMapRig.made)
        XCTAssertEqual(map.program, PointerMapRig.program)
        XCTAssertEqual(map.mask, .max)

        let segments = PointerMapRig.libraries.flatMap(\.segments)
        var stretches: [(UInt64, UInt64)] = PointerMapRig.regions.map { ($0.start, $0.length) }
        stretches += segments.map { ($0.start, max($0.length, 1)) }
        var edges: [UInt64] = []
        for (start, length) in stretches {
            for edge in [start, start + (length - 1)] as [UInt64] { edges += [edge &- 1, edge, edge &+ 1] }
        }
        for address in edges {
            XCTAssertTrue(map.region(of: address) == PointerMapRig.regions.first { address >= $0.start && address - $0.start < $0.length })
            // Of several the one that begins last.
            var slow: PointerMapSpot?, start: UInt64 = 0
            for (library, one) in PointerMapRig.libraries.enumerated() {
                for (segment, part) in one.segments.enumerated()
                where address >= part.start && address - part.start < part.length && part.start >= start {
                    (slow, start) = (PointerMapSpot(library: library, segment: segment, offset: address - part.start), part.start)
                }
            }
            let spot = map.spot(of: address)
            XCTAssertTrue(spot == slow)
            if let spot { XCTAssertEqual(map.address(of: spot), address) }
        }
        for (library, segment, offset) in [(0, 0, 0x1000), (0, 2, 0), (0, 4, 0), (0, -1, 0), (2, 0, 0), (3, 0, 0), (-1, 0, 0),
                                           (1, 2, 0x100)] as [(Int, Int, UInt64)] {
            XCTAssertNil(map.address(of: PointerMapSpot(library: library, segment: segment, offset: offset)))
        }
    }

    // MARK: The writer

    func testWhatDoesNotFitTogetherIsNotSavedAndTheOldMapStays() throws {
        let file = file()
        try PointerMapRig.write(PointerMapRig.pairs(100, seed: 2), to: file)
        let old = try Data(contentsOf: file), program = PointerMapRig.libraries[0], region = PointerMapRig.regions[0]
        let past = PointerMapLibrary(entry: program.entry, uuid: nil, isApple: false,
                                     segments: [.init(name: "", start: .max, length: 2, access: [])])
        let rows: [(String, PointerPair, UInt64, [PointerMapLibrary], [PointerMapRegion])] = [
            ("a place in no region", .init(place: 0x1000, value: 0), .max, [], PointerMapRig.regions),
            ("a place before a region", .init(place: 0xFFFF, value: 0), .max, [], [region]),
            ("no regions", .init(place: 0x1_0000, value: 0), .max, [], []),
            ("signature bits", .init(place: 0x1_0000, value: 1 << 47), (1 << 47) - 1, [], PointerMapRig.regions),
            ("two programs", .init(place: 0x1_0000, value: 0), .max, [program, program], PointerMapRig.regions),
            ("a segment past the end", .init(place: 0x1_0000, value: 0), .max, [past], PointerMapRig.regions),
            ("regions over one another", .init(place: 0x1_0000, value: 0), .max, [], [region, region]),
            ("an empty region", .init(place: 0x1_0000, value: 0), .max, [], [region, .init(start: 1, length: 0, tag: .heap, access: [])]),
        ]
        for (what, pair, mask, libraries, regions) in rows {
            let writer = try PointerMapRig.writer(file, mask: mask)
            try writer.add([pair])
            XCTAssertEqual(PointerMapRig.fault { try writer.finish(libraries: libraries, regions: regions, names: []) }, .notWhole, what)
            XCTAssertEqual(PointerMapRig.fault { try writer.add([]) }, .notWhole, what)
            XCTAssertTrue(try Data(contentsOf: file) == old, what)
            XCTAssertEqual(try PointerMapRig.inFolder(file), ["a.map"], what)
        }
    }

    func testTheLimitOfTheFileHoldsToTheByte() throws {
        let file = file(), pairs = Array(Set(PointerMapRig.pairs(9000, seed: 3)))
        try PointerMapRig.write(pairs, to: file)
        let size = UInt64(try Data(contentsOf: file).count)
        XCTAssertGreaterThan(size, PointerMap.size(ofPairs: UInt64(pairs.count)))
        XCTAssertEqual(PointerMap.size(ofPairs: 10_000_000), 320_000_256)
        XCTAssertEqual(PointerMap.size(ofPairs: .max), .max)
        XCTAssertEqual(try PointerMap(opening: file).size, Int(size))
        XCTAssertNil(PointerMapRig.fault { try PointerMapRig.write(pairs, to: file, limit: size) })
        XCTAssertEqual(PointerMapRig.fault { try PointerMapRig.write(pairs, to: file, limit: size - 1) }, .tooLarge)
        // Already while pairs come in.
        let writer = try PointerMapRig.writer(file, limit: 100_000)
        XCTAssertEqual(PointerMapRig.fault { try writer.add(pairs) }, .tooLarge)
        XCTAssertEqual(PointerMapRig.fault { try writer.finish(libraries: [], regions: [], names: []) }, .tooLarge)
        XCTAssertEqual(writer.memory.now, 0)
        XCTAssertEqual(try PointerMapRig.inFolder(file), ["a.map"])
    }

    func testAFailedCallOrACancelAtEachStepLeavesTheOldMapAndNothingElse() throws {
        let file = file(), pairs = PointerMapRig.pairs(9000, seed: 4)
        try PointerMapRig.write(PointerMapRig.pairs(10, seed: 5), to: file)
        let old = try Data(contentsOf: file)
        let clean = PointerMapSteps(), other = file.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("b/b.map")
        try PointerMapRig.write(pairs, to: other, calls: clean.calls)
        let new = try Data(contentsOf: other), steps = clean.all
        XCTAssertGreaterThan(steps.count, 20)
        XCTAssertEqual(steps.last, .rename)
        XCTAssertTrue(steps.contains(.clone) && steps.contains(.sync) && steps.contains(.read))

        for (step, kind) in steps.enumerated() {
            for code in [ENOSPC, EIO, nil] {
                let what = "step \(step), \(kind), \(code.map(String.init) ?? "cancel")"
                let calls = PointerMapSteps(), writer = try PointerMapRig.writer(file, calls: calls.calls)
                calls.at(step, code: code) { if code == nil { writer.cancel() } }
                let fault = PointerMapRig.fault {
                    try writer.add(pairs)
                    try writer.finish(libraries: PointerMapRig.libraries, regions: PointerMapRig.regions, names: PointerMapRig.names)
                }
                // Without a clone the bytes are copied; a cancel during the last step comes too late.
                let isDone = kind == .clone && code != nil || kind == .rename && code == nil
                XCTAssertEqual(fault, isDone ? nil : code == nil ? .cancelled : code == ENOSPC ? .diskFull : .cannotWrite, what)
                XCTAssertTrue(try Data(contentsOf: file) == (isDone ? new : old), what)
                XCTAssertEqual(try PointerMapRig.inFolder(file), ["a.map"], what)
                XCTAssertEqual(writer.memory.now, 0, what)
                if isDone { try old.write(to: file) } else { XCTAssertEqual(PointerMapRig.fault { try writer.add([]) }, fault, what) }
            }
        }
    }

    func testCancelAndTheEndBetweenCalls() throws {
        let file = file(), pairs = PointerMapRig.pairs(5000, seed: 6)
        var writer: PointerMapWriter? = try PointerMapRig.writer(file)
        try writer?.add(pairs)
        writer?.cancel()
        XCTAssertEqual(writer?.memory.now, 0, "at once, not at the next call")
        XCTAssertEqual(PointerMapRig.fault { try writer?.finish(libraries: [], regions: [], names: []) }, .cancelled)
        writer = try PointerMapRig.writer(file)
        try writer?.add(pairs)
        writer = nil
        XCTAssertEqual(try PointerMapRig.inFolder(file), [], "a writer that is let go")

        let last = try PointerMapRig.writer(file)
        try last.finish(libraries: [], regions: PointerMapRig.regions, names: [])
        last.cancel()
        XCTAssertEqual(PointerMapRig.fault { try last.add(pairs) }, .closed)
        XCTAssertEqual(PointerMapRig.fault { try last.finish(libraries: [], regions: [], names: []) }, .closed)
        XCTAssertEqual(try PointerMapRig.inFolder(file), ["a.map"])
    }

    func testWritesThatTakeOnlyAPartAreGoneOnWith() throws {
        let file = file(), pairs = PointerMapRig.pairs(4000, seed: 7)
        var calls = PointerMapCalls()
        calls.file.write = { pwrite($0, $1, min($2, 1000), $3) }
        calls.file.read = { pread($0, $1, min($2, 1000), $3) }
        try PointerMapRig.write(pairs, to: file, calls: calls)
        let map = try PointerMap(opening: file)
        try map.check()
        XCTAssertEqual(map.count, Set(pairs).count)
    }

    // MARK: Who can read it

    func testOnlyThisPersonCanReadItAndNoBackupTakesIt() throws {
        let file = file(), folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let rights = { (path: String) in (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]) as? Int }
        let isLeftOut = { (path: String) in getxattr(path, "com.apple.metadata:com_apple_backup_excludeItem", nil, 0, 0, 0) > 0 }
        let steps = PointerMapSteps(), seen = LiveCount()
        let writer = try PointerMapRig.writer(file, calls: steps.calls)
        // The only named file while it is written.
        steps.at(3) {
            for name in (try? PointerMapRig.inFolder(file)) ?? [] {
                let path = folder.appendingPathComponent(name).path
                if name.hasPrefix(PointerMapPassing.writing), rights(path) == 0o600, isLeftOut(path) { seen.add() }
            }
        }
        try writer.add(PointerMapRig.pairs(100, seed: 8))
        try writer.finish(libraries: [], regions: PointerMapRig.regions, names: [])
        XCTAssertEqual(seen.peak, 1)
        XCTAssertEqual(rights(folder.path), 0o700)
        XCTAssertEqual(rights(file.path), 0o600)
        XCTAssertTrue(isLeftOut(file.path))

        // A folder that is a link is not used.
        let link = folder.deletingLastPathComponent().appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        XCTAssertEqual(PointerMapRig.fault { _ = try PointerMapRig.writer(link.appendingPathComponent("a.map")) }, .folder)
    }

    func testOnlyWhatACrashLeftIsTakenAway() throws {
        let file = file(), folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let left = PointerMapPassing.writing + UUID().uuidString, clone = PointerMapPassing.opening + UUID().uuidString
        let held = PointerMapPassing.writing + UUID().uuidString
        for name in [left, clone, held, "a.map", "passing-notes", UUID().uuidString] {
            try Data([1]).write(to: folder.appendingPathComponent(name))
        }
        let descriptor = open(folder.appendingPathComponent(held).path, O_RDWR | O_EXLOCK | O_NONBLOCK)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { close(descriptor) }
        let all = try PointerMapRig.inFolder(file)
        PointerMapPassing.sweep(folder)
        XCTAssertEqual(try PointerMapRig.inFolder(file), all, "touched a moment ago")
        PointerMapPassing.sweep(folder, now: Date(timeIntervalSinceNow: 120))
        XCTAssertEqual(try PointerMapRig.inFolder(file), all.filter { $0 != left && $0 != clone })
    }

    func testNoTextCarriesAnAddressAPathOrAName() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProcessMemoryCore")
        let sources = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { source in ["PointerMap", "PointerSearch", "PointerResults"].contains { source.lastPathComponent.hasPrefix($0) } }
        XCTAssertGreaterThanOrEqual(sources.count, 9)
        for source in sources {
            let text = try String(contentsOf: source, encoding: .utf8)
            for word in ["print(", "NSLog", "Logger", "os_log", "dump(", "fatalError(", "syslog", "stderr"] {
                XCTAssertFalse(text.contains(word), "\(source.lastPathComponent): \(word)")
            }
        }
        let file = file()
        try PointerMapRig.write(PointerMapRig.pairs(20, seed: 9), to: file)
        let map = try PointerMap(opening: file)
        let search = try PointerSearch(map, from: .init(address: 0x1_1010))
        let things: [Any] = [PointerSearchCrew(search), search, search.settings, search.branch, PointerPath(start: .init(library: 1, segment: 2, offset: 3), offsets: [4]),
                             map, map.libraries, map.regions, map.names, map.libraries[0].segments, map.pairs(pointingInto: 0 ... .max),
                             Array(map.pairs(pointingInto: 0 ... .max)), map.spot(of: 0x1_1010) as Any, try PointerMapRig.writer(file)] + (try PointerResultsRig.things(map, file.deletingLastPathComponent()))
        for thing in things {
            for text in ["\(thing)", String(reflecting: thing)] {
                XCTAssertNil(text.firstMatch(of: /\d|Secret|example|__|Game|dylib/), "\(type(of: thing))")
            }
        }
        let words = PointerMapFault.allCases.map(PointerMapWords.fault) + PointerMapFault.allCases.map(PointerResultsWords.fault)
        // One sentence is the same for both: that it was cancelled.
        XCTAssertEqual(Set(words).count, words.count - 1)
        for text in words {
            XCTAssertTrue(text.hasSuffix(".") && text.count < 70, text)
            XCTAssertNil(text.firstMatch(of: /[\d\/]/), text)
        }
    }

    // MARK: Measured, not judged

    func testHowLongAMillionPairsTake() throws {
        guard ProcessInfo.processInfo.environment["PROSPER_HEAVY_TESTS"] == "1" else { throw XCTSkip("heavy only") }
        let file = file(), pairs = PointerMapRig.pairs(1_000_000, seed: 10), clock = ContinuousClock()
        let writer = try PointerMapWriter(file: file, mask: .max, limits: .init(memory: 8 << 20))
        let written = try clock.measure {
            try writer.add(pairs)
            try writer.finish(libraries: PointerMapRig.libraries, regions: PointerMapRig.regions, names: [])
        }
        var map: PointerMap?
        let opened = try clock.measure { map = try PointerMap(opening: file) }
        var random = PointerMapSeed(state: 11), found = 0
        let asked = clock.measure {
            for _ in 0..<10_000 {
                let range = PointerMap.range(around: pairs[Int(random.next() % 1_000_000)].value, below: 2048)
                for pair in map!.pairs(pointingInto: range).reversed().prefix(3) { found += pair.place == 0 ? 0 : 1 }
            }
        }
        print("MAP 1,000,000 pairs written in \(written), \(writer.runs) runs; opened in \(opened); 10,000 ranges in \(asked), \(found) pairs")
    }
}
