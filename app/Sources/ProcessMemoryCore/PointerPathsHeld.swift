import Foundation

/// #3478: the paths of one search, open, in the order a person looks at them, each followed anew in the running program.
///
/// The file stays in the order they were found in. The order is a list of row numbers: 4 MB for a million paths, and 16 MB more while it
/// is made, which reads every row once.
package final class PointerPathsHeld: Sendable, PointerMapPrivate {
    package let results: PointerResults
    private let mask: UInt64
    /// Of each library and segment of the file: where it is in the running program.
    private let starts: [[UInt64?]]
    private let order: [UInt32]

    package var count: Int { results.count }

    /// `map`: the one that was searched. Nothing of it is kept.
    convenience init(_ results: PointerResults, _ map: PointerMap) { self.init(results, in: map.libraries, mask: map.mask) }

    /// #3613: paths from an earlier start, without a map. `loaded`: the files of the program that runs now, as they lie now
    /// (`PointerMapLibrary.all`). A library that is not among them, or is there twice, leads nowhere.
    package convenience init(_ results: PointerResults, in loaded: [PointerMapLibrary], mask: UInt64 = PointerMapSettings.addressBits) {
        self.init(results, loaded, mask, Self.order(results, isCancelled: { false }) ?? [])
    }

    /// #3617: nil: it was cancelled while every row was read for the order, or while that was made.
    package convenience init?(_ results: PointerResults, in loaded: [PointerMapLibrary], isCancelled: () -> Bool) {
        guard let order = Self.order(results, isCancelled: isCancelled) else { return nil }
        self.init(results, loaded, PointerMapSettings.addressBits, order)
    }

    private init(_ results: PointerResults, _ loaded: [PointerMapLibrary], _ mask: UInt64, _ order: [UInt32]) {
        self.order = order
        self.results = results
        self.mask = mask
        let match = PointerResultsMatch(results.libraries, loaded)
        starts = results.libraries.enumerated().map { library, one in
            one.segments.indices.map { segment in
                match.path(PointerResultsPath(library: library, segment: segment, offset: 0, offsets: [])).flatMap { spot in
                    let now = loaded[spot.start.library].segments[spot.start.segment]
                    return now.length > 0 ? now.start : nil
                }
            }
        }
    }

    /// The main program first, then fewer steps, then the smaller sum of the offsets, each without its sign; then as they were found.
    private static func order(_ results: PointerResults, isCancelled: () -> Bool) -> [UInt32]? {
        // A search keeps MemoryPathsWish.mostPaths at most.
        var keys: [(key: UInt64, row: UInt32)] = []
        keys.reserveCapacity(results.count)
        for row in 0..<results.count {
            if row % 4096 == 0, isCancelled() { return nil }
            keys.append((key(results.row(row), results.libraries), UInt32(clamping: row)))
        }
        var compared = 0
        do {
            try keys.sort {
                compared &+= 1
                if compared % 65_536 == 0, isCancelled() { throw PointerMapFault.cancelled }
                return ($0.key, $0.row) < ($1.key, $1.row)
            }
        } catch { return nil }
        return keys.map(\.row)
    }

    /// One bit, four for the steps, the rest for the sum.
    static func key(_ path: PointerResultsPath?, _ libraries: [PointerResultsLibrary]) -> UInt64 {
        guard let path, libraries.indices.contains(path.library) else { return .max }
        var sum: UInt64 = 0
        for offset in path.offsets {
            let (next, over) = sum.addingReportingOverflow(offset.magnitude)
            sum = over ? .max : next
        }
        return (libraries[path.library].isProgram ? 0 : 1 << 63) | UInt64(min(path.offsets.count, 15)) << 59 | min(sum, 1 << 59 - 1)
    }

    /// `room`: bytes the page may take over the wire; one row always fits. `read`: so many bytes of the running program, or nil. Gives nil
    /// when a row cannot be read from the file.
    package func page(from: Int, count: Int, bytes: Int, room: Int, read: (UInt64, Int) throws(ReadFault) -> [UInt8]?) throws(ReadFault) -> MemoryPathsPage? {
        var libraries: [MemoryPathsLibrary] = [], numbers: [Int: Int] = [:], rows: [MemoryPath] = [], left = room
        let first = min(max(from, 0), order.count)
        for place in first..<first + min(max(count, 0), order.count - first) {
            guard let path = results.row(Int(order[place])), let distance = results.distance(of: path) else { return nil }
            var library: MemoryPathsLibrary?
            // The library's number, the distance, the offsets with their count, where it leads, and the bytes with their mark.
            left -= 4 + 8 + 4 + 8 * path.offsets.count + 1 + 8 + 1 + 4 + bytes
            if numbers[path.library] == nil {
                let source = results.libraries[path.library]
                let new = MemoryPathsLibrary(name: Self.cut(source.name), isProgram: source.isProgram)
                left -= 4 + new.name.utf8.count + 1
                library = new
            }
            guard left >= 0 || rows.isEmpty else { break }
            if let library {
                numbers[path.library] = libraries.count
                libraries.append(library)
            }
            rows.append(MemoryPath(library: numbers[path.library] ?? 0, distance: distance, offsets: path.offsets, now: try follow(path, bytes, read)))
        }
        return MemoryPathsPage(count: order.count, libraries: libraries, rows: rows)
    }

    private static func cut(_ name: String) -> String {
        guard name.utf8.count > MemoryPathsPage.longestName else { return name }
        var kept = String.UnicodeScalarView(), room = MemoryPathsPage.longestName
        for scalar in name.unicodeScalars {
            room -= scalar.utf8.count
            guard room >= 0 else { break }
            kept.append(scalar)
        }
        return String(kept)
    }

    /// Cut with the map's mask, or a signed pointer would lead nowhere.
    private func follow(_ path: PointerResultsPath, _ bytes: Int, _ read: (UInt64, Int) throws(ReadFault) -> [UInt8]?) throws(ReadFault) -> MemoryPath.Now {
        guard let start = starts[path.library][path.segment] else { return .broken(step: 0) }
        let (first, over) = start.addingReportingOverflow(path.offset)
        guard !over else { return .broken(step: 0) }
        var at = first
        for (step, offset) in path.offsets.enumerated() {
            guard let held = try read(at, 8), held.count == 8 else { return .broken(step: step + 1) }
            let value = held.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) } & mask
            guard let next = UInt64(exactly: Int128(value) + Int128(offset)) else { return .broken(step: step + 1) }
            at = next
        }
        return .at(at, try read(at, bytes))
    }
}
