import Foundation

/// #3193: the paths a search has found, from a file.
///
/// Opening checks everything but the rows: the mark, the version, the head's own sum, every length against the file's, the
/// settings and the libraries (they are read into memory). Damaged rows are nil or wrong, but never lead outside; `check`
/// looks at each one. The object has its own copy (`PointerMapMapping`): the file can be replaced, cut or deleted meanwhile.
///
/// It can be read without the map it came from. `match` leads to a map, that one or another.
public final class PointerResults: Sendable, PointerMapPrivate {
    /// When the map was made that was searched, and the program's own file in it.
    public let mapMade: Date
    public let program: UUID?
    /// #3480: what these paths were last checked against. Nil: never.
    public let checked: PointerResultsChecked?
    /// The address the search began at.
    public let target: UInt64
    public let settings: PointerSearchSettings
    public let end: PointerResultsEnd
    /// #3479: how many starts of the program these paths have lived through (`PointerComparison.starts`). Nil: not told.
    public let starts: Int?
    public let count: Int
    /// Bytes of the file.
    public let size: Int
    /// Those paths start in, and nothing else of the map.
    public let libraries: [PointerResultsLibrary]

    private let mapping: PointerMapMapping
    private let rowSum: UInt64
    private let rowSize: Int
    /// Of each library's segments, as in `libraries`.
    private let distances: [[UInt64]]

    /// Without the settings and the libraries, some kilobytes: to be shown beforehand.
    public static func size(ofPaths paths: UInt64, depth: Int) -> UInt64 {
        guard PointerSearchSettings.depths.contains(depth) else { return .max }
        var head = PointerResultsHead()
        (head.depth, head.count) = (UInt32(depth), paths)
        return head.layout?.total ?? .max
    }

    public convenience init(opening file: URL) throws(PointerMapFault) { try self.init(opening: file, calls: PointerMapCalls()) }

    convenience init(opening file: URL, calls: PointerMapCalls) throws(PointerMapFault) {
        try self.init(PointerMapMapping(file, calls: calls))
    }

    init(_ mapping: PointerMapMapping) throws(PointerMapFault) {
        let bytes = mapping.bytes
        let head = try PointerResultsHead(reading: bytes)
        guard let layout = head.layout, let tablesAt = Int(exactly: layout.settings), tablesAt <= bytes.count,
              let count = Int(exactly: head.count) else { throw .damaged }
        let tables = try PointerResultsTables(reading: UnsafeRawBufferPointer(rebasing: bytes[tablesAt...]), head: head)
        self.mapping = mapping
        self.count = count
        size = bytes.count
        mapMade = Date(timeIntervalSince1970: Double(head.mapMilliseconds) / 1000)
        (program, target, end, rowSum) = (head.program, head.target, head.end, head.rowSum)
        starts = head.starts > 0 ? Int(head.starts) : nil
        checked = head.checked
        (settings, libraries) = (tables.settings, tables.libraries)
        rowSize = Int(PointerResultsRow.size(depth: tables.settings.depth))
        distances = tables.libraries.map { $0.segments.map(\.distance) }
    }

    /// #3613: its file, for another program of ours.
    package func handed() throws(PointerHandFault) -> PointerHandedFile { try PointerHandedFile(mapping) }

    // MARK: Rows

    /// `row` is below `count` and `index` below the words of a row: each caller sees to that. The head's layout has shown
    /// that all rows are in the file.
    private func word(_ row: Int, _ index: Int) -> UInt64 {
        UInt64(littleEndian: mapping.bytes.load(fromByteOffset: PointerMapHead.size + row * rowSize + index * 8, as: UInt64.self))
    }

    /// Nil when the row names what is not in the table or has no possible count of offsets.
    private func parts(_ row: Int) -> (library: Int, segment: Int, count: Int)? {
        let parts = PointerResultsRow.parts(ofFirst: word(row, 0))
        guard distances.indices.contains(parts.library), parts.segment < distances[parts.library].count,
              (1...settings.depth).contains(parts.count) else { return nil }
        return parts
    }

    /// Nil: a damaged row, or there is none of this number.
    public func row(_ number: Int) -> PointerResultsPath? {
        guard number >= 0, number < count, let parts = parts(number) else { return nil }
        return PointerResultsPath(library: parts.library, segment: parts.segment, offset: word(number, 1),
                                  offsets: (0..<parts.count).map { Int64(bitPattern: word(number, 2 + $0)) })
    }

    /// As many as there are of these, each at its place, nil for a damaged one. They are copied: ask for a page, not for all.
    public func rows(_ range: Range<Int>) -> [PointerResultsPath?] { range.clamped(to: 0..<count).map(row) }

    /// How far the start of a path of this file lay from the start of its library when the map was made, so "Game+0x12A4C0"
    /// can be shown without the map. Nil: this file has no such library or segment, or no address is that far (damage).
    public func distance(of path: PointerResultsPath) -> UInt64? {
        guard distances.indices.contains(path.library), distances[path.library].indices.contains(path.segment) else { return nil }
        let (distance, over) = distances[path.library][path.segment].addingReportingOverflow(path.offset)
        return over ? nil : distance
    }

    // MARK: The full check

    /// Reads every row: its start in the table and no further from its library than an address can be, a possible count of
    /// offsets, nothing behind them, and all rows as they were written (by a sum over them, so by chance and not by proof).
    public func check(isCancelled: () -> Bool = { false }) throws(PointerMapFault) {
        var sum: UInt64 = 0
        for row in 0..<count {
            if row % 4096 == 0, isCancelled() { throw .cancelled }
            guard let parts = parts(row),
                  !distances[parts.library][parts.segment].addingReportingOverflow(word(row, 1)).overflow else { throw .damaged }
            for index in 0..<2 + settings.depth {
                let word = word(row, index)
                guard index < 2 + parts.count || word == 0 else { throw .damaged }
                sum = PointerResultsRow.sum(sum, word)
            }
        }
        guard sum == rowSum else { throw .damaged }
        if isCancelled() { throw .cancelled }
    }

    /// Where the starts of this file are in a map. Make it once for all rows.
    public func match(_ map: PointerMap) -> PointerResultsMatch { PointerResultsMatch(libraries, map.libraries) }
}

/// The way from a file's own numbers to those of one map: a library by its path, a segment by its name.
public struct PointerResultsMatch: Sendable, PointerMapPrivate {
    /// Numbers of the file's libraries the map does not have. A path that is there twice, in the file or in the map, counts
    /// as not there: nothing tells which one is meant.
    public let missing: [Int]
    /// Numbers of those the map has with another UUID: another version, so offsets may lead elsewhere. Not refused.
    public let changed: [Int]
    /// For each library of the file: its number in the map, and its segments'.
    private let numbers: [(library: Int, segments: [Int?])?]

    /// #3479: from the numbers of one map to those of another.
    init(_ from: PointerMap, _ map: PointerMap) {
        self.init(from.libraries.map { library in
            var known = PointerResultsLibrary(library), before: [String: Int] = [:]
            // The distance is only for showing.
            known.segments = library.segments.map { segment in
                defer { before[segment.name, default: 0] += 1 }
                return PointerResultsSegment(name: segment.name, before: before[segment.name] ?? 0, distance: 0)
            }
            return known
        }, map.libraries)
    }

    /// `loaded`: those of a map, or of a program that runs (#3480).
    init(_ libraries: [PointerResultsLibrary], _ loaded: [PointerMapLibrary]) {
        let ours = Dictionary(grouping: libraries.indices) { libraries[$0].path }
        let theirs = Dictionary(grouping: loaded.indices) { loaded[$0].entry.path }
        var missing: [Int] = [], changed: [Int] = []
        numbers = libraries.enumerated().map { number, library in
            guard ours[library.path]?.count == 1, let found = theirs[library.path], found.count == 1, let at = found.first else {
                missing.append(number)
                return nil
            }
            if loaded[at].uuid != library.uuid { changed.append(number) }
            var named: [String: [Int]] = [:]
            for (index, segment) in loaded[at].segments.enumerated() { named[segment.name, default: []].append(index) }
            return (at, library.segments.map { named[$0.name]?.dropFirst($0.before).first })
        }
        (self.missing, self.changed) = (missing, changed)
    }

    /// The path in the map's numbers. Nil: its library or segment is not there. Where the segment has become shorter,
    /// `PointerMap.address(of:)` of the start can still be nil.
    public func path(_ path: PointerResultsPath) -> PointerPath? {
        guard numbers.indices.contains(path.library), let library = numbers[path.library],
              library.segments.indices.contains(path.segment), let segment = library.segments[path.segment] else { return nil }
        return PointerPath(start: PointerMapSpot(library: library.library, segment: segment, offset: path.offset), offsets: path.offsets)
    }
}
