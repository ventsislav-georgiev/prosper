import Foundation

/// #3186: which places of a program held an address of another place, at one moment, from a file.
///
/// Opening checks what everything else stands on, and is cheap: the mark, the version, the head's own sum, that each part
/// lies exactly where counts and lengths put it and the last ends with the file, and the libraries, regions and names
/// whole (they are read into memory). It does not look at the pairs. In a file whose pairs are damaged or out of order a
/// question can get a wrong answer, but never reads outside. `check` looks at every pair.
///
/// The object has its own copy (`PointerMapMapping`): the file can be replaced, cut or deleted meanwhile.
public final class PointerMap: Sendable, PointerMapPrivate {
    public let made: Date
    /// What a value was cut with before it was kept. Following a path has to cut the same way.
    public let mask: UInt64
    /// The program's own file.
    public let program: UUID?
    /// Pairs in the map, each counted once.
    public let count: Int
    /// Bytes of the file.
    public let size: Int
    public let libraries: [PointerMapLibrary]
    /// In order of their start.
    public let regions: [PointerMapRegion]
    public let names: [PointerMapName]

    private let mapping: PointerMapMapping
    let pairSum: UInt64
    /// Every segment as an entry of its own, and which library and segment it is.
    private let segments: PlaceLibraries
    private let spots: [(library: Int, segment: Int)]

    private enum Order { case byValue, byPlace }

    /// About how large the file gets: to be shown beforehand. While it is written, as much again is needed.
    public static func size(ofPairs pairs: UInt64) -> UInt64 {
        let (bytes, over) = pairs.multipliedReportingOverflow(by: UInt64(2 * PointerMapHead.pairSize))
        let (sum, overToo) = bytes.addingReportingOverflow(UInt64(PointerMapHead.size))
        return over || overToo ? .max : sum
    }

    public convenience init(opening file: URL) throws(PointerMapFault) { try self.init(opening: file, calls: PointerMapCalls()) }

    convenience init(opening file: URL, calls: PointerMapCalls) throws(PointerMapFault) {
        try self.init(PointerMapMapping(file, calls: calls))
    }

    init(_ mapping: PointerMapMapping) throws(PointerMapFault) {
        let bytes = mapping.bytes
        let head = try PointerMapHead(reading: bytes)
        guard let range = head.tableRange(in: bytes.count), let count = Int(exactly: head.pairs) else { throw .damaged }
        let tables = try PointerMapTables(reading: UnsafeRawBufferPointer(rebasing: bytes[range]), head: head)
        self.mapping = mapping
        self.count = count
        size = bytes.count
        made = Date(timeIntervalSince1970: Double(head.madeMilliseconds) / 1000)
        (mask, program, pairSum) = (head.mask, head.program, head.pairSum)
        (libraries, regions, names) = (tables.libraries, tables.regions, tables.names)
        var spots: [(library: Int, segment: Int)] = [], entries: [PlaceEntry] = []
        for (at, library) in tables.libraries.enumerated() {
            for (number, segment) in library.segments.enumerated() {
                spots.append((at, number))
                entries.append(PlaceEntry(name: segment.name, path: "", start: segment.start, size: segment.length))
            }
        }
        self.spots = spots
        segments = PlaceLibraries(entries, number: 0)
    }

    /// #3194: the same map as an object of its own, for one thread. Each question counts references to the map and its lists;
    /// several threads that count on the same object wait for one another most of the time. The bytes are shared.
    func twin() -> PointerMap { PointerMap(twinOf: self) }

    private init(twinOf map: PointerMap) {
        mapping = PointerMapMapping(sharing: map.mapping)
        (made, mask, program, count, size, pairSum) = (map.made, map.mask, map.program, map.count, map.size, map.pairSum)
        (libraries, regions, names) = (map.libraries, map.regions, map.names)
        // Copied one by one: a list that is only assigned is the same object.
        spots = map.spots.map { $0 }
        segments = PlaceLibraries(map.segments.entries.map { $0 }, number: 0)
    }

    /// #3613: its file, for another program of ours. Refused with the names of kept rows in it: what a person typed stays here.
    package func handed() throws(PointerHandFault) -> PointerHandedFile {
        guard names.isEmpty else { throw .hasOwnNames }
        return try PointerHandedFile(mapping)
    }

    // MARK: Pairs

    /// `index` is below `count`: each caller sees to that. The head's layout has shown that both parts are in the file.
    private func key(_ order: Order, _ index: Int) -> PointerKey {
        let at = PointerMapHead.size + ((order == .byPlace ? count : 0) + index) * PointerMapHead.pairSize
        return PointerKey(first: UInt64(littleEndian: mapping.bytes.load(fromByteOffset: at, as: UInt64.self)),
                          second: UInt64(littleEndian: mapping.bytes.load(fromByteOffset: at + 8, as: UInt64.self)))
    }

    /// The first index from `low` on whose key is there; `count` when none is. Ends for pairs in any order.
    private func first(_ order: Order, from low: Int = 0, where isThere: (PointerKey) -> Bool) -> Int {
        var low = low, high = count
        while low < high {
            let middle = low + (high - low) / 2
            if isThere(key(order, middle)) { high = middle } else { low = middle + 1 }
        }
        return low
    }

    /// From `below` before the address to `above` after it, both counted, cut at the first and the last address.
    public static func range(around address: UInt64, below: UInt64 = 0, above: UInt64 = 0) -> ClosedRange<UInt64> {
        let (low, under) = address.subtractingReportingOverflow(below)
        let (high, over) = address.addingReportingOverflow(above)
        return (under ? 0 : low)...(over ? .max : high)
    }

    /// Every pair that points into the range, the lowest value first. Nothing is copied: take as many as are wanted.
    /// `.reversed()` begins with the smallest distance to the range's end.
    public func pairs(pointingInto range: ClosedRange<UInt64>) -> PointerMapPairs {
        let low = first(.byValue) { $0.first >= range.lowerBound }
        // From `low` on, so the end is never before it, whatever the file holds.
        return PointerMapPairs(map: self, startIndex: low, endIndex: first(.byValue, from: low) { $0.first > range.upperBound })
    }

    /// Where the pointer at this place points. Of several values for one place, the lowest.
    public func value(at place: UInt64) -> UInt64? {
        let index = first(.byPlace) { $0.first >= place }
        guard index < count else { return nil }
        let found = key(.byPlace, index)
        return found.first == place ? found.second : nil
    }

    /// Whether a pointer lies at a place that is no multiple of 8: only a map of a smaller step has such. Reads every pair when
    /// there is none, and asks for a stop on the way.
    func hasPlacesOffEight(_ isCancelled: () -> Bool) throws(PointerCompareFault) -> Bool {
        for index in 0..<count {
            if index % 4096 == 0, isCancelled() { throw .cancelled }
            if key(.byPlace, index).first % 8 != 0 { return true }
        }
        return false
    }

    fileprivate func pair(_ index: Int) -> PointerPair {
        precondition((0..<count).contains(index))
        let key = key(.byValue, index)
        return PointerPair(place: key.second, value: key.first)
    }

    // MARK: Places

    /// Of segments over one another the one that begins last, as in `PlaceLibraries`.
    public func spot(of address: UInt64) -> PointerMapSpot? {
        guard let index = segments.index(at: address) else { return nil }
        return PointerMapSpot(library: spots[index].library, segment: spots[index].segment,
                              offset: address - segments.entries[index].start)
    }

    /// Nil when this map has no such library or segment, or the offset lies behind the segment's end.
    public func address(of spot: PointerMapSpot) -> UInt64? {
        guard libraries.indices.contains(spot.library),
              libraries[spot.library].segments.indices.contains(spot.segment) else { return nil }
        let segment = libraries[spot.library].segments[spot.segment]
        // No overflow: `isWhole` has added the length.
        return spot.offset < segment.length ? segment.start + spot.offset : nil
    }

    public func region(of address: UInt64) -> PointerMapRegion? {
        var low = 0, high = regions.count
        while low < high {
            let middle = low + (high - low) / 2
            if regions[middle].start <= address { low = middle + 1 } else { high = middle }
        }
        guard low > 0, let last = regions[low - 1].last, address <= last else { return nil }
        return regions[low - 1]
    }

    // MARK: The full check

    /// Reads every pair: both orders sorted, none twice, both the pairs that were written (by a sum over them, so by
    /// chance and not by proof), every place in a region that was kept, no value with bits the mask cuts.
    public func check(isCancelled: () -> Bool = { false }) throws(PointerMapFault) {
        for order in [Order.byValue, .byPlace] {
            var sum: UInt64 = 0, before: PointerKey?, region = 0
            for index in 0..<count {
                if index % 4096 == 0, isCancelled() { throw .cancelled }
                let key = key(order, index), pair = order == .byPlace ? key : key.swapped
                if let before, before >= key { throw .damaged }
                before = key
                sum &+= PointerKey.mixed(place: pair.first, value: pair.second)
                guard pair.second & ~mask == 0 else { throw .damaged }
                guard order == .byPlace else { continue }
                while region < regions.count, let last = regions[region].last, last < key.first { region += 1 }
                guard region < regions.count, regions[region].start <= key.first else { throw .damaged }
            }
            guard sum == pairSum else { throw .damaged }
        }
        if isCancelled() { throw .cancelled }
    }
}

/// Pairs of a map, read when they are looked at.
public struct PointerMapPairs: RandomAccessCollection, Sendable, PointerMapPrivate {
    fileprivate let map: PointerMap
    public let startIndex: Int
    public let endIndex: Int

    public subscript(index: Int) -> PointerPair { map.pair(index) }
}
