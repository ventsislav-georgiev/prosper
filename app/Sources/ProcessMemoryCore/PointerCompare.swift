import Foundation

/// #3479: a saved map of another start of the program, and the address the value had then.
public struct PointerCompareMap: Sendable, PointerMapPrivate {
    public let map: PointerMap
    public let address: UInt64

    public init(_ map: PointerMap, address: UInt64) { (self.map, self.address) = (map, address) }

    /// With the address this row of the list had when the map was made. Nil: the map does not know the row.
    public init?(_ map: PointerMap, row: KeptID) {
        guard let address = map.address(ofRow: row) else { return nil }
        self.init(map, address: address)
    }
}

/// #3479: a path that is right by chance dies when the program is started again. So a path of `searched` counts only when it
/// leads to the value in every one of `maps` too; the others are thrown away before anybody sees them.
///
/// A start is found in the other map by the path of its library and the name of its segment (`PointerResultsMatch`), so it
/// does not matter where the libraries lay. What is not there, or is shorter there, leads nowhere: the path does not count.
///
/// Nothing of it is ever logged.
public struct PointerComparison: Sendable, PointerMapPrivate {
    public static let mostMaps = 16

    public let searched: PointerMap
    public let maps: [PointerCompareMap]
    /// For each of `maps`: which libraries of `searched` it does not have, and which it has in another version. Neither is
    /// refused; the numbers are those of `searched.libraries`.
    public let matches: [PointerResultsMatch]
    private let others: [Other]
    /// Of each library of `searched`: where its first segment is in `Other.starts`.
    private let firsts: [Int]

    private struct Other: Sendable, PointerMapPrivate {
        let map: PointerMap
        let address: UInt64
        /// Where each segment of the searched map is in this one.
        let starts: [(start: UInt64, length: UInt64)?]

        func leads(from segment: Int, _ offset: UInt64, _ offsets: [Int64], _ questions: inout Int) -> Bool {
            guard starts.indices.contains(segment), let start = starts[segment], offset < start.length else { return false }
            // No overflow: opening the map has added the length.
            var at = start.start + offset
            for offset in offsets {
                questions += 1
                guard let value = map.value(at: at), let next = UInt64(exactly: Int128(value) + Int128(offset)) else { return false }
                at = next
            }
            return at == address
        }
    }

    /// Can read every pair of the maps once (see `otherStep`), so not on the main thread; `isCancelled` is asked meanwhile.
    public init(_ searched: PointerMap, with maps: [PointerCompareMap], isCancelled: () -> Bool = { false }) throws(PointerCompareFault) {
        guard maps.count <= Self.mostMaps else { throw .tooManyMaps }
        for (number, one) in maps.enumerated() {
            guard !one.map.isSame(as: searched), !maps[..<number].contains(where: { $0.map.isSame(as: one.map) }) else {
                throw .sameMap(number)
            }
            guard one.map.programPath == searched.programPath else { throw .otherProgram(number) }
            guard one.map.mask == searched.mask else { throw .otherMask(number) }
            guard one.map.region(of: one.address) != nil else { throw .address(number) }
        }
        // The slow question last.
        if !maps.isEmpty, try searched.hasPlacesOffEight(isCancelled) {
            for (number, one) in maps.enumerated() {
                guard try one.map.hasPlacesOffEight(isCancelled) else { throw .otherStep(number) }
            }
        }
        (self.searched, self.maps) = (searched, maps)
        var firsts: [Int] = [], count = 0
        for library in searched.libraries {
            firsts.append(count)
            count += library.segments.count
        }
        self.firsts = firsts
        matches = maps.map { PointerResultsMatch(searched, $0.map) }
        others = zip(maps, matches).map { one, match in
            Other(map: one.map, address: one.address, starts: searched.libraries.enumerated().flatMap { library, entry in
                entry.segments.indices.map { segment in
                    let spot = match.path(PointerResultsPath(library: library, segment: segment, offset: 0, offsets: []))?.start
                    return spot.map { one.map.libraries[$0.library].segments[$0.segment] }.map { ($0.start, $0.length) }
                }
            })
        }
    }

    /// How many starts of the program a path has lived through that counts here, the searched one among them. Maps in which
    /// the program lies at the same address count as one start: they were most likely made without a new start in between.
    public var starts: Int {
        Set(([searched] + maps.map(\.map)).map { map in map.libraries.first { $0.entry.isProgram }?.entry.start }).count
    }

    /// #3613: how many libraries of `searched` at least one of `maps` does not have, and how many at least one has in another
    /// version. One that is missing in one map and another version in the next counts in both.
    public var missing: Int { Set(matches.flatMap(\.missing)).count }
    public var changed: Int { Set(matches.flatMap(\.changed)).count }

    /// The number of the first map in which this path of `searched` does not lead to the value. Nil: it does in all.
    /// `questions` grows by the values that were looked up.
    func refusal(of path: PointerPath, _ questions: inout Int) -> Int? {
        guard firsts.indices.contains(path.start.library) else { return others.isEmpty ? nil : 0 }
        let segment = firsts[path.start.library] + path.start.segment
        for number in others.indices where !others[number].leads(from: segment, path.start.offset, path.offsets, &questions) {
            return number
        }
        return nil
    }

    /// The same with nothing in it that another thread uses: see `PointerMap.twin`. `searched` is that one's twin already. The
    /// lists nobody asks here are copied too: a search is copied at each step, and with it all it holds is counted.
    func twin(_ searched: PointerMap) -> PointerComparison { PointerComparison(twinOf: self, searched) }

    private init(twinOf comparison: PointerComparison, _ searched: PointerMap) {
        self.searched = searched
        // Copied one by one: a list that is only assigned is the same object.
        (maps, matches) = (comparison.maps.map { $0 }, comparison.matches.map { $0 })
        others = comparison.others.map { Other(map: $0.map.twin(), address: $0.address, starts: $0.starts.map { $0 }) }
        firsts = comparison.firsts.map { $0 }
    }
}

/// Why no search begins. The number is that of the map in the list that was handed in, from 0.
public enum PointerCompareFault: Error, Equatable, Sendable {
    case tooManyMaps
    /// It is the searched one or stands in the list before.
    case sameMap(Int)
    case otherProgram(Int)
    /// Pointers were cut in another way, so there is no one way to follow a path in both.
    case otherMask(Int)
    /// In no memory that was kept in the map.
    case address(Int)
    /// The searched map has pointers at places that are no multiple of eight and this one has none, so it was made with a
    /// wider step and right paths would be thrown away. A map does not say its step. The other way round does no harm.
    case otherStep(Int)
    case cancelled
}

public enum PointerCompareWords {
    public static func fault(_ fault: PointerCompareFault) -> String {
        switch fault {
        case .tooManyMaps: "Paths can be compared with at most \(PointerComparison.mostMaps) saved maps."
        case .sameMap: "This saved map is already used. Choose one from another start of the program."
        case .otherProgram: "This saved map is of another program."
        case .otherMask: "This saved map was made with other settings for pointers, so paths cannot be compared with it."
        case .address: "This address is not in the memory of this saved map."
        case .otherStep: "This saved map looks at fewer places than the searched one, so right paths would be lost. Save it again with the same step."
        case .cancelled: "This was cancelled."
        }
    }

    /// For a library that is in `PointerResultsMatch.changed`.
    public static let changed = "This file was another version then, so its paths may lead elsewhere."
}

extension PointerMap {
    /// The same map, from the same file or a copy of it. By the moment and a sum over all pairs, so by chance and not by proof.
    func isSame(as other: PointerMap) -> Bool {
        self === other || made == other.made && program == other.program && count == other.count && size == other.size && pairSum == other.pairSum
    }

    /// #3613: of the program's own file when the map was made: whoever takes a map compares it with the program it has open.
    public var programPath: String? { libraries.first { $0.entry.isProgram }?.entry.path }
}
