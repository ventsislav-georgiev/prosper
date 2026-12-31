import Foundation

/// #3435: the hits of one piece for types that found the same places.
struct TypeHits: Sendable {
    /// As in `ScanTypes`.
    let types: UInt16
    /// At the step of these types, their size.
    let hits: PieceHits
}

extension ScanRule {
    /// One compare for all types of `types` that would find the same with it. A type the typed number does not fit has none.
    func tests(of types: UInt16) -> [(types: UInt16, rule: ScanRule)] {
        // Only bits are looked at: a decimal compares as a whole number does.
        let isBare = kind == .same || kind == .changed || kind == .unknown
        var result: [(types: UInt16, rule: ScanRule)] = []
        for part in parts where types & ScanTypes.bit(part.type) != 0 {
            let bit = ScanTypes.bit(part.type)
            let twin = result.firstIndex {
                $0.rule.type.size == part.type.size && (isBare || kind == .exact && !$0.rule.type.isDecimal && !part.type.isDecimal)
            }
            if let twin { result[twin].types |= bit } else { result.append((bit, part)) }
        }
        return result
    }
}

/// #3435: the pieces of a search for all number types at once. Each type is compared at its own step by the loops of a
/// search for that type alone. The hit is the place, with the types that found it.
extension ScanWork {
    /// Bytes kept for each hit of a short list, whatever its types.
    private static let room = 8

    func firstAll(_ piece: Piece, _ buffer: Buffer) throws(ScanStop) {
        let now = buffer.first(piece.length)
        let bad = try read(0..<piece.length, of: piece, into: now)
        var found: [TypeHits] = []
        for test in rule.tests(of: ScanTypes.all) {
            let size = test.rule.type.size
            var hits = compare(test.rule, UnsafeRawBufferPointer(now), nil, starts: piece.starts, step: size)
            for range in bad { hits.remove(slots(touching: range, of: hits.slots, size: size, step: size)) }
            if hits.count > 0 { found.append(TypeHits(types: test.types, hits: hits)) }
        }
        try keepAll(piece, found, UnsafeRawBufferPointer(now))
    }

    func nextAll(_ piece: Piece, _ held: ScanBlock, _ buffer: Buffer, _ oldBuffer: Buffer?) throws(ScanStop) {
        switch held.form {
        case .typed(let offsets, let types, let values): try nextFew(piece, offsets, types, values, buffer)
        case .typedDense(let places, let groups, let copy):
            let now = buffer.first(piece.length)
            let bad = try read(0..<piece.length, of: piece, into: now)
            let old = oldBuffer?.first(piece.length)
            if let old { try loadOld(copy, into: old) }
            var left: [TypeHits] = [], found: [TypeHits] = []
            for group in groups {
                var held = group.hits
                for range in bad { held.remove(slots(touching: range, of: held.slots, size: held.step, step: held.step)) }
                if held.count == 0 { continue }
                if !bad.isEmpty { left.append(TypeHits(types: group.types, hits: held)) }
                for test in rule.tests(of: group.types) {
                    var hits = compare(test.rule, UnsafeRawBufferPointer(now), old.map { UnsafeRawBufferPointer($0) },
                                       starts: piece.starts, step: held.step)
                    hits.keep(in: held)
                    if hits.count > 0 { found.append(TypeHits(types: test.types, hits: hits)) }
                }
            }
            if !bad.isEmpty { countDropped(places.count - Self.places(of: left, starts: piece.starts).count) }
            try keepAll(piece, found, UnsafeRawBufferPointer(now))
        default: preconditionFailure("another search")
        }
    }

    /// Reads only the pages with hits, and compares the values packed one behind the other, each in 8 bytes.
    private func nextFew(_ piece: Piece, _ offsets: [UInt32], _ types: [UInt16], _ values: [UInt8], _ buffer: Buffer) throws(ScanStop) {
        let now = buffer.first(piece.length), room = Self.room
        let bad = try readPages(of: offsets.lazy.map { Int($0)..<min(Int($0) + room, piece.length) }, piece, into: now)
        var places: [UInt32] = [], held: [UInt16] = [], new: [UInt8] = [], old: [UInt8] = [], next = 0
        for (index, place) in offsets.enumerated() {
            let offset = Int(place)
            while next < bad.count, bad[next].upperBound <= offset { next += 1 }
            let good = min(next < bad.count ? bad[next].lowerBound : .max, now.count) - offset
            // A longer type may end where nothing can be read, and a shorter one not.
            let left = types[index] & ScanTypes.fitting(good)
            if left == 0 { continue }
            places.append(place)
            held.append(left)
            Self.append(UnsafeRawBufferPointer(now), offset, to: &new)
            old.append(contentsOf: values[index * room..<(index + 1) * room])
        }
        countDropped(offsets.count - places.count)

        var fits = [UInt16](repeating: 0, count: places.count)
        for test in rule.tests(of: held.reduce(0, |)) {
            let hits = new.withUnsafeBytes { new in old.withUnsafeBytes { compare(test.rule, new, $0, starts: new.count, step: room) } }
            hits.forEachOffset { fits[$0 / room] |= held[$0 / room] & test.types }
        }
        var foundPlaces: [UInt32] = [], foundTypes: [UInt16] = [], foundValues: [UInt8] = []
        for (index, types) in fits.enumerated() where types != 0 {
            foundPlaces.append(places[index])
            foundTypes.append(types)
            foundValues.append(contentsOf: new[index * room..<(index + 1) * room])
        }
        if !foundPlaces.isEmpty { try add(piece, .typed(offsets: foundPlaces, types: foundTypes, values: foundValues)) }
    }

    /// The 8 bytes from here on; zeros behind the end of the piece.
    private static func append(_ now: UnsafeRawBufferPointer, _ offset: Int, to list: inout [UInt8]) {
        let end = min(offset + room, now.count)
        list.append(contentsOf: now[offset..<end])
        for _ in end..<offset + room { list.append(0) }
    }

    /// Each place once, whatever its types: a bit for each byte of the piece.
    private static func places(of found: [TypeHits], starts: Int) -> PieceHits {
        if let all = found.first(where: { $0.hits.isAll && $0.hits.step == 1 }) { return all.hits }
        var words = [UInt64](repeating: 0, count: (starts + 63) / 64)
        for one in found {
            if one.hits.step == 1, !one.hits.isAll {
                for (index, word) in one.hits.words.enumerated() { words[index] |= word }
            } else {
                one.hits.forEachOffset { words[$0 / 64] |= 1 << UInt64($0 % 64) }
            }
        }
        return PieceHits(slots: starts, words: words)
    }

    private func keepAll(_ piece: Piece, _ found: [TypeHits], _ now: UnsafeRawBufferPointer) throws(ScanStop) {
        guard !found.isEmpty else { return }
        let places = Self.places(of: found, starts: piece.starts)
        guard ScanBlock.isSparse(count: places.count, slots: places.slots, width: 2 + Self.room) else {
            var copy = OldCopy(of: now)
            try write(&copy, now)
            return try add(piece, .typedDense(places, found, copy))
        }
        var offsets: [UInt32] = [], types: [UInt16] = [], values: [UInt8] = []
        places.forEachOffset { offset in
            offsets.append(UInt32(offset))
            types.append(TypeHits.types(at: offset, in: found))
            Self.append(now, offset, to: &values)
        }
        try add(piece, .typed(offsets: offsets, types: types, values: values))
    }
}

extension TypeHits {
    static func types(at offset: Int, in found: [TypeHits]) -> UInt16 {
        found.reduce(0) { $1.hits.has(offset: offset) ? $0 | $1.types : $0 }
    }
}
