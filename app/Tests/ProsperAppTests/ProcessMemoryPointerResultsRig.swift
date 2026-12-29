import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3193: made-up paths in a made-up map. The same seed gives the same paths.
enum PointerResultsRig {
    static let target: UInt64 = 0x7000_0000_1238

    /// Two segments of one name in the last.
    static let libraries = PointerMapRig.libraries + [
        PointerMapLibrary(entry: .init(name: "libTwice.dylib", path: "/Users/example/libTwice.dylib", start: 0x9_0000, size: 0x9000),
                          uuid: UUID(uuidString: "11111111-2222-3333-4444-555555555555"), isApple: false, segments: [
                              .init(name: "__DATA", start: 0x9_0000, length: 0x1000, access: .read),
                              .init(name: "__TEXT", start: 0x9_2000, length: 0x1000, access: .read),
                              .init(name: "__DATA", start: 0x9_4000, length: 0x2000, access: .read)]),
    ]

    static func map(_ folder: URL, _ libraries: [PointerMapLibrary] = libraries) throws -> PointerMap {
        let file = folder.appendingPathComponent("maps/\(UUID().uuidString).map")
        try PointerMapRig.writer(file).finish(libraries: libraries, regions: [], names: [])
        return try PointerMap(opening: file)
    }

    /// Every field but one other than it is by itself.
    static func settings(_ depth: Int) -> PointerSearchSettings {
        var settings = PointerSearchSettings()
        (settings.depth, settings.largestOffset, settings.offsetsPerStep, settings.step) = (depth, 4096, depth == 5 ? 7 : nil, 4)
        (settings.stopsAtStart, settings.startsInAppleLibraries, settings.negativeOffsets) = (false, true, true)
        (settings.lastOffsets, settings.lastOffsetDifference) = ([-16], 8)
        (settings.lowestStart, settings.highestStart, settings.mostPaths) = (1, .max - 1, 5_000_000)
        return settings
    }

    /// Starts at both ends of each segment and in it; one step to all there are; offsets of every size and sign.
    static func paths(_ count: Int, depth: Int, seed: UInt64, in libraries: [PointerMapLibrary] = libraries) -> [PointerPath] {
        var random = PointerMapSeed(state: seed), starts: [(library: Int, segment: Int)] = []
        for (library, one) in libraries.enumerated() {
            for (segment, part) in one.segments.enumerated() where part.length > 0 { starts.append((library, segment)) }
        }
        let some: [Int64] = [0, -8, 8, .min, .max, -1, 1 << 32]
        var paths: [PointerPath] = []
        for number in 0..<count {
            let start = starts[Int(random.next() % UInt64(starts.count))]
            let length = libraries[start.library].segments[start.segment].length
            let places: [UInt64] = [0, length - 1, random.next() % length]
            var offsets: [Int64] = []
            for _ in 0...number % depth {
                let isOne = random.next() % 4 == 0, any = random.next()
                offsets.append(isOne ? some[Int(any % UInt64(some.count))] : Int64(any % 8192) - 4096)
            }
            paths.append(PointerPath(start: PointerMapSpot(library: start.library, segment: start.segment, offset: places[number % 3]),
                                     offsets: offsets))
        }
        return paths
    }

    static func writer(_ file: URL, _ map: PointerMap, depth: Int = 5, limit: UInt64 = 1 << 30, free: UInt64 = 0, block: Int = 1 << 12,
                       calls: PointerMapCalls = PointerMapSteps().calls) throws -> PointerResultsWriter {
        try PointerResultsWriter(file: file, map: map, target: target, settings: settings(depth), limits: .init(file: limit, free: free),
                                 block: block, calls: calls)
    }

    @discardableResult
    static func write(_ paths: [PointerPath], to file: URL, _ map: PointerMap, depth: Int = 5) throws -> [UInt8] {
        let writer = try writer(file, map, depth: depth)
        try writer.add(paths)
        try writer.finish(.done)
        return [UInt8](try Data(contentsOf: file))
    }

    /// A path in words that hold in every numbering.
    struct Told: Hashable {
        var library, segment: String
        var before: Int
        var offset: UInt64
        var offsets: [Int64]
    }

    static func told(_ path: PointerPath, _ libraries: [PointerMapLibrary] = libraries) -> Told {
        let library = libraries[path.start.library], name = library.segments[path.start.segment].name
        return Told(library: library.entry.path, segment: name,
                    before: library.segments[..<path.start.segment].count { $0.name == name },
                    offset: path.start.offset, offsets: path.offsets)
    }

    /// Nil among them: a row that cannot be read.
    static func told(_ results: PointerResults) -> [Told?] {
        results.rows(0..<results.count).map { path in
            path.map {
                let library = results.libraries[$0.library], segment = library.segments[$0.segment]
                return Told(library: library.path, segment: segment.name, before: segment.before, offset: $0.offset, offsets: $0.offsets)
            }
        }
    }

    /// One of each type that holds something private, for the row that looks at texts.
    static func things(_ map: PointerMap, _ folder: URL) throws -> [Any] {
        let file = folder.appendingPathComponent("a.paths"), writer = try writer(file, map)
        try writer.add([PointerPath(start: .init(library: 1, segment: 2, offset: 3), offsets: [4])])
        try writer.finish(.done)
        let results = try PointerResults(opening: file), match = results.match(map), row = try XCTUnwrap(results.row(0))
        return [writer, results, results.libraries, results.libraries[0].segments, results.settings, row, results.rows(0..<1), match,
                match.path(row) as Any]
    }
}
