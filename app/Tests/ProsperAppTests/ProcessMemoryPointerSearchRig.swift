import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3187: small made-up programs, and a second search that is slow and simple.
enum SearchRig {
    static let program: UInt64 = 0x10_0000, own: UInt64 = 0x20_0000, apple: UInt64 = 0x30_0000, heap: UInt64 = 0x40_0000
    static let top: UInt64 = .max - 0xFFF

    static let regions: [PointerMapRegion] = [
        .init(start: 0, length: 0x1000, tag: .other, access: .read),
        .init(start: program, length: 0x1_0000, tag: .other, access: [.read, .write]),
        .init(start: own, length: 0x1_0000, tag: .other, access: [.read, .write]),
        .init(start: apple, length: 0x1_0000, tag: .other, access: [.read, .write]),
        .init(start: heap, length: 0x1000_0000, tag: .heap, access: [.read, .write]),
        .init(start: top, length: 0x1000, tag: .stack, access: [.read, .write]),
    ]

    static let libraries: [PointerMapLibrary] = [
        library("libSecretSystem.dylib", apple, isApple: true),
        library("Secret", program, isProgram: true),
        library("libSecretOwn.dylib", own),
    ]

    /// Two segments that touch, so a spot is more than an offset in the library.
    private static func library(_ name: String, _ start: UInt64, isProgram: Bool = false, isApple: Bool = false) -> PointerMapLibrary {
        PointerMapLibrary(entry: .init(name: name, path: "/Users/example/\(name)", start: start, size: 0x1_0000, isProgram: isProgram),
                          uuid: nil, isApple: isApple, segments: [
                              .init(name: "__CONST", start: start, length: 0x40, access: .read),
                              .init(name: "__DATA", start: start + 0x40, length: 0xFFC0, access: [.read, .write])])
    }

    static func map(_ pairs: [PointerPair], _ file: URL, names: [PointerMapName] = []) throws -> PointerMap {
        let writer = try PointerMapWriter(file: file, mask: .max, limits: .init(memory: 8 << 20))
        try writer.add(pairs)
        try writer.finish(libraries: libraries, regions: regions, names: names)
        return try PointerMap(opening: file)
    }

    static func pairs(_ list: [(UInt64, UInt64)]) -> [PointerPair] { list.map { PointerPair(place: $0.0, value: $0.1) } }

    /// Few places and values close together, some at both ends of all addresses, some places with two values.
    static func some(_ count: Int, seed: UInt64) -> [PointerPair] {
        var random = PointerMapSeed(state: seed)
        func place() -> UInt64 {
            let kind = random.next() % 16
            let start = kind < 3 ? program : kind < 5 ? own : kind == 5 ? apple : kind == 6 ? 0 : kind == 7 ? top + 0xE00 : heap
            return start + random.next() % (kind < 8 ? 0x200 : 0x900) / 8 * 8
        }
        var pairs: [PointerPair] = []
        while pairs.count < count {
            let at = place(), near = random.next() % 10
            let to = place(), off = near < 7 ? 0 : near < 9 ? 4 : random.next() % 8
            pairs.append(PointerPair(place: at, value: to + off))
            if random.next() % 12 == 0 { pairs.append(PointerPair(place: at, value: place())) }
        }
        return pairs
    }

    static func settings(_ change: (inout PointerSearchSettings) -> Void) -> PointerSearchSettings {
        var settings = PointerSearchSettings()
        change(&settings)
        return settings
    }

    /// Every path by looking at all pairs for each open way, all ways of one length before the longer ones.
    static func slow(_ pairs: [PointerPair], to target: UInt64, _ settings: PointerSearchSettings) -> [[Int64]] {
        var lowest: [UInt64: UInt64] = [:]
        for pair in pairs { lowest[pair.place] = min(lowest[pair.place] ?? .max, pair.value) }
        let held = lowest.map { ($0.key, $0.value) }, known = Array(settings.lastOffsets.reversed())
        var ways: [(places: [UInt64], offsets: [Int64])] = [([target], [])], found: [[Int64]] = []
        for length in 0..<settings.depth {
            var longer: [(places: [UInt64], offsets: [Int64])] = []
            for way in ways {
                guard let address = way.places.last else { continue }
                var hits: [Int64: [UInt64]] = [:]
                for (place, value) in held {
                    let offset = Int128(address) - Int128(value)
                    let isNear = length < known.count
                        ? abs(offset - Int128(known[length])) <= Int128(settings.lastOffsetDifference)
                        : abs(offset) <= Int128(settings.largestOffset) && (offset >= 0 || settings.negativeOffsets)
                    if isNear, offset % Int128(settings.step) == 0 { hits[Int64(offset), default: []].append(place) }
                }
                let middle = length < known.count ? known[length] : 0
                // Nearest first; of two as near the larger offset, so the lower value.
                let order = hits.keys.sorted { (abs($0 - middle), -$0) < (abs($1 - middle), -$1) }
                for offset in order.prefix(length == 0 ? .max : settings.offsetsPerStep ?? .max) {
                    for place in hits[offset] ?? [] where !way.places.contains(place) {
                        let kind = [program: settings.startsInProgram, own: settings.startsInOwnLibraries,
                                    apple: settings.startsInAppleLibraries]
                        let isStart = kind.contains { place >= $0.key && place < $0.key + 0x1_0000 && $0.value }
                            && length + 1 >= known.count
                        if isStart, place >= settings.lowestStart, place <= settings.highestStart {
                            found.append([Int64(place)] + [offset] + way.offsets)
                        }
                        if !(isStart && settings.stopsAtStart) { longer.append((way.places + [place], [offset] + way.offsets)) }
                    }
                }
            }
            ways = longer
        }
        return found.sorted { $0.lexicographicallyPrecedes($1) }
    }

    /// Every setting alone, then mixtures. Each changes `near`.
    static func rows() -> [(String, (inout PointerSearchSettings) -> Void)] {
        let far = near.largestOffset
        var rows: [(String, (inout PointerSearchSettings) -> Void)] = [
            ("near", { _ in }), ("defaults", { $0 = PointerSearchSettings() }), ("depth 1", { $0.depth = 1 }), ("depth 2", { $0.depth = 2 }),
            ("depth 7", { $0.depth = 7 }), ("offset 0", { $0.largestOffset = 0 }), ("one per step", { $0.offsetsPerStep = 1 }),
            ("all per step", { ($0.offsetsPerStep, $0.depth) = (nil, 4) }), ("step 4", { $0.step = 4 }), ("step 1", { $0.step = 1 }),
            ("go on at starts", { $0.stopsAtStart = false }), ("not the program", { $0.startsInProgram = false }),
            ("not its own", { $0.startsInOwnLibraries = false }), ("Apple's too", { $0.startsInAppleLibraries = true }),
            ("negative", { ($0.negativeOffsets, $0.depth) = (true, 4) }), ("last", { $0.lastOffsets = [16, 8] }),
            ("last, about", { ($0.lastOffsets, $0.lastOffsetDifference) = ([-16, 0], 32) }),
            ("start range", { ($0.lowestStart, $0.highestStart) = (SearchRig.program + 0x80, SearchRig.program + 0x180) }),
        ]
        var random = PointerMapSeed(state: 3187)
        for number in 0..<40 {
            let r = (0..<12).map { _ in random.next() }
            rows.append(("mixture \(number)", {
                $0.depth = 1 + Int(r[0] % 4)
                $0.largestOffset = [0, 40, 100, far][Int(r[1] % 4)]
                $0.offsetsPerStep = [1, 2, 3, nil][Int(r[2] % 4)]
                $0.step = [8, 4, 1][Int(r[3] % 3)]
                $0.stopsAtStart = r[4] % 2 == 0
                ($0.startsInProgram, $0.startsInOwnLibraries, $0.startsInAppleLibraries) = (r[5] % 3 > 0, r[6] % 2 == 0, true)
                $0.negativeOffsets = r[7] % 2 == 0
                $0.lastOffsets = Array([Int64(r[8] % 5) * 8, Int64(r[9] % 5) * 8 - 16].prefix(min(Int(r[10] % 3), $0.depth)))
                $0.lastOffsetDifference = [0, 8, 30][Int(r[11] % 3)]
                if r[11] % 5 == 0 { $0.highestStart = SearchRig.own + 0x100 }
            }))
        }
        return rows
    }

    static var near: PointerSearchSettings { settings { ($0.largestOffset, $0.depth) = (256, 4) } }

    static func targets(_ pairs: [PointerPair], seed: UInt64) -> [UInt64] {
        [pairs[3].value + 24, heap + 0x600, ([.max - 7, 0x40, top + 0xF00] as [UInt64])[Int(seed)]]
    }

    /// Objects of 32 to 512 bytes; three in four pointers lead to the start of one, a few objects are known to many, and
    /// one place in 500 is fixed. With three targets.
    static func million(_ file: URL) throws -> (map: PointerMap, targets: [UInt64]) {
        var random = PointerMapSeed(state: 12), objects: [(start: UInt64, size: UInt64)] = [], at = heap
        while objects.count < 250_000 {
            objects.append((at, 32 << (random.next() % 5)))
            at += objects[objects.count - 1].size
        }
        func object() -> (start: UInt64, size: UInt64) {
            let known = random.next() % 10 == 0 ? 1000 : UInt64(objects.count)
            return objects[Int(random.next() % known * (UInt64(objects.count) / known))]
        }
        var pairs = Set<PointerPair>(), places = Set<UInt64>()
        while pairs.count < 1_000_000 {
            let holder = objects[Int(random.next() % 250_000)], to = object()
            let place = pairs.count % 500 == 0 ? program + random.next() % 0x2000 * 8 : holder.start + random.next() % (holder.size / 8) * 8
            let value = to.start + (random.next() % 4 == 0 ? random.next() % (to.size / 8) * 8 : 0)
            if places.insert(place).inserted || random.next() % 1000 == 0 { pairs.insert(PointerPair(place: place, value: value)) }
        }
        return (try Self.map(Array(pairs), file), [objects[777].start + 16, objects[123_456].start + 24, objects[249_000].start])
    }

    /// Back from the target (heap + 8): `fans[0]` places that hold it, each of them held by `fans[1]`, and so on; the last
    /// ones lie in the program. As many paths as the fans multiplied, each with one step for each fan.
    static func tree(_ fans: [Int]) -> [PointerPair] {
        var pairs: [PointerPair] = [], ends = [heap], next = heap
        for (level, fan) in fans.enumerated() {
            let isLast = level == fans.count - 1
            if isLast { next = program - 8 }
            ends = ends.flatMap { end in
                (0..<fan).map { _ in
                    next += isLast ? 8 : 0x1000
                    pairs.append(PointerPair(place: next, value: end))
                    return next
                }
            }
        }
        return pairs
    }
}
