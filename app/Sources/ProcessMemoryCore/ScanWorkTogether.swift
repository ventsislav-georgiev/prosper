import Foundation

/// #3435: the hits of one piece for several values that stand together: few, so always a list.
struct TogetherHits: Sendable {
    /// Values of the line, gaps too, and bytes of a hit.
    let parts: Int, width: Int
    private(set) var places: [UInt32] = []
    /// For each hit one for each value: how far behind the place.
    private(set) var distances: [UInt16] = []
    /// The values, one hit behind the other, gaps left out.
    private(set) var values: [UInt8] = []

    init(_ line: ScanTogether) { (parts, width) = (line.parts.count, line.width) }

    var each: Int { 4 + 2 * parts + width }
    var memory: Int { places.count * each }

    mutating func append(_ place: Int, _ found: [Int], _ line: ScanTogether, _ now: UnsafeRawBufferPointer) {
        places.append(UInt32(place))
        for (part, at) in zip(line.parts, found) {
            // Below the longest stretch, which is 1,024.
            distances.append(UInt16(at - place))
            if !part.isGap { values.append(contentsOf: now[at..<at + part.size]) }
        }
    }

    /// Where each value of this hit lies in the piece.
    func found(_ index: Int) -> [Int] { distances[index * parts..<(index + 1) * parts].map { Int(places[index]) + Int($0) } }

    func bytes(_ index: Int) -> ArraySlice<UInt8> { values[index * width..<(index + 1) * width] }

    /// #3458: only these, by their places in the list.
    func kept(_ indices: [Int]) -> TogetherHits {
        var kept = self
        kept.places = indices.map { places[$0] }
        kept.distances = indices.flatMap { distances[$0 * parts..<($0 + 1) * parts] }
        kept.values = indices.flatMap { bytes($0) }
        return kept
    }
}

extension ScanWork {
    func firstTogether(_ piece: Piece, _ buffer: Buffer, _ finder: TogetherFinder, _ line: ScanTogether) throws(ScanStop) {
        let now = buffer.first(piece.length)
        var bad = try read(0..<piece.length, of: piece, into: now)[...]
        finder.begin(UnsafeRawBufferPointer(now), at: piece.address)
        var hits = TogetherHits(line), room = 0
        for word in 0..<(piece.starts + 63) / 64 {
            var left = finder.starts(word)
            while left != 0 {
                let place = word * 64 + left.trailingZeroBitCount
                left &= left - 1
                if place >= piece.starts { break }
                while let first = bad.first, first.upperBound <= place { bad.removeFirst() }
                // One place can take a while where a value may come again.
                try check()
                guard finder.isFound(at: place, before: bad.first?.lowerBound ?? now.count) else { continue }
                if hits.memory + hits.each > room { room += try grow(hits.each) }
                hits.append(place, finder.places, line, UnsafeRawBufferPointer(now))
            }
        }
        shrink(room)
        if !hits.places.isEmpty { try add(piece, .together(hits)) }
    }

    /// A line of the same values looks at each where it was found. One of other values looks anew from the same place.
    func nextTogether(_ piece: Piece, _ held: TogetherHits, _ buffer: Buffer, _ finder: TogetherFinder?) throws(ScanStop) {
        guard let was = heldTogether else { preconditionFailure("no line") }
        let now = buffer.first(piece.length), bytes = UnsafeRawBufferPointer(now)
        var bad = try readPages(of: held.places.lazy.map { Int($0)..<min(Int($0) + self.readWidth, piece.length) }, piece, into: now)[...]
        finder?.begin(bytes, at: piece.address)
        let line = rule.together, isAlike = line.map { $0.parts.map(\.size) == was.parts.map(\.size) && $0.parts.map(\.isGap) == was.parts.map(\.isGap) } ?? true
        let kept = rule.isNot ? was : line ?? was
        var hits = TogetherHits(kept), lost = 0, room = 0
        for index in held.places.indices {
            try check()
            let place = Int(held.places[index]), found = held.found(index)
            while let first = bad.first, first.upperBound <= place { bad.removeFirst() }
            let good = min(bad.first?.lowerBound ?? .max, bytes.count)
            guard zip(was.parts, found).allSatisfy({ $0.isGap || $1 + $0.size <= good }) else {
                lost += 1
                continue
            }
            var places = found, fits: Bool
            switch rule.kind {
            case .same, .changed:
                var at = 0
                let old = held.bytes(index)
                fits = zip(was.parts, found).allSatisfy { part, place in
                    if part.isGap { return true }
                    defer { at += part.size }
                    return old.dropFirst(at).prefix(part.size).elementsEqual(bytes[place..<place + part.size])
                } == (rule.kind == .same)
            default:
                guard let finder else { preconditionFailure("no finder") }
                if isAlike { fits = finder.holds(found) } else {
                    fits = finder.isFound(at: place, before: good)
                    if fits, !rule.isNot { places = finder.places }
                }
                fits = fits != rule.isNot
            }
            guard fits else { continue }
            if hits.memory + hits.each > room { room += try grow(hits.each) }
            hits.append(place, places, kept, bytes)
        }
        countDropped(lost)
        shrink(room)
        if !hits.places.isEmpty { try add(piece, .together(hits)) }
    }
}
