import Foundation

// #3540: what the search along pointers of two groups and the search below one object have in common.

/// The pointers still to be followed. They go level by level, so the shorter ways come first.
struct StructureWayQueue<Lead: Sendable>: Sendable, PointerMapPrivate {
    private var level: [Lead], next: [Lead] = [], at = 0
    /// #3495: the bytes of both. Those of a level go when all of it was looked at.
    private var levelBytes = 0, nextBytes = 0
    var waiting: Int { levelBytes + nextBytes }

    init(_ first: Lead) { level = [first] }

    /// Those of this level that were not looked at, or the next level. Empty: there is none any more.
    mutating func rest() -> ArraySlice<Lead> {
        if at == level.count { (level, next, at, levelBytes, nextBytes) = (next, [], 0, nextBytes, 0) }
        return level[at...]
    }
    /// The first one of `rest`.
    mutating func pop() -> Lead? {
        guard at < level.count else { return nil }
        at += 1
        return level[at - 1]
    }
    mutating func add(_ lead: Lead, bytes: Int) {
        nextBytes += bytes
        next.append(lead)
    }
    mutating func clear() { (level, next, at, levelBytes, nextBytes) = ([], [], 0, 0, 0) }
}

extension MemorySpot {
    /// Memory can be read or not in pieces of this size.
    private static let line: UInt64 = 4_096

    /// `count` bytes from `start` on, which has to have room for them below the end of all addresses.
    static func pieces(from start: UInt64, count: Int) -> [MemorySpot] {
        var spots: [MemorySpot] = [], from = start
        let end = start + UInt64(count)
        while from < end {
            let to = end - from > line - from % line ? from + (line - from % line) : end
            spots.append(MemorySpot(address: from, count: Int(to - from)))
            from = to
        }
        return spots
    }
}

/// The second reading of what was found: first the pointers, the shorter ways before the longer ones, then the values.
struct StructureWayAgain: Sendable, PointerMapPrivate {
    private let ways: [StructurePath], sizes: [Int], objects: Int
    /// The last one is that of the values.
    private var stages: [[StructurePath]] = [], starts: [[Int128]: [UInt64]]
    /// Of the first stage, object by object in each of its places.
    private var got: [[UInt8]?] = [], asked: [(place: Int, size: Int)] = []

    init(addresses: [UInt64], ways: [(path: StructurePath, size: Int)]) {
        (self.ways, sizes, objects, starts) = (ways.map(\.path), ways.map(\.size), addresses.count, [[]: addresses])
        let pointers = Set(ways.flatMap { way in way.path.pointers.indices.map { Array(way.path.pointers[...$0]) } })
        for count in 1...max(pointers.map(\.count).max() ?? 1, 1) {
            let some = pointers.filter { $0.count == count }.map { StructurePath(pointers: Array($0.dropLast()), offset: $0.last ?? 0) }
            if !some.isEmpty { stages.append(some) }
        }
        if !ways.isEmpty { stages.append(self.ways) }
    }

    /// Empty: `values` and `address` are there.
    mutating func question() -> [MemorySpot] {
        while let stage = stages.first {
            let isValues = stages.count == 1
            var spots: [MemorySpot] = [], room = MemorySearch.mostBytes
            while got.count < stage.count * objects, spots.count < MemorySearch.most {
                let (place, object) = got.count.quotientAndRemainder(dividingBy: objects)
                let size = isValues ? sizes[place] : StructureWaySearch.pointerStep
                if let address = address(stage[place], object), address <= UInt64.max - UInt64(size) {
                    if !spots.isEmpty, size > room { break }
                    room -= size
                    asked.append((got.count, size))
                    spots.append(MemorySpot(address: address, count: size))
                }
                got.append(nil)
            }
            if !spots.isEmpty { return spots }
            if isValues { return [] }
            for place in stage.indices {
                starts[stage[place].pointers + [stage[place].offset]] = got[place * objects..<(place + 1) * objects].map { $0.map { StructureWaySearch.target(StructureWaySearch.word($0, 0)) } ?? 0 }
            }
            stages.removeFirst()
            got = []
        }
        return []
    }

    /// Of another number than was asked for: nothing could be read.
    mutating func take(_ answers: [[UInt8]?]) {
        if answers.count == asked.count { for (one, answer) in zip(asked, answers) where answer?.count == one.size { got[one.place] = answer } }
        asked = []
    }

    /// One for each object. Nil: it cannot be read, or the way leads nowhere now.
    func values(_ way: Int) -> [[UInt8]?] { (0..<objects).map { got.indices.contains(way * objects + $0) ? got[way * objects + $0] : nil } }
    func address(_ way: Int, _ object: Int) -> UInt64? { address(ways[way], object) }

    private func address(_ path: StructurePath, _ object: Int) -> UInt64? {
        guard let start = starts[path.pointers]?[object], start != 0 else { return nil }
        return UInt64(exactly: Int128(start) + path.offset)
    }
}
