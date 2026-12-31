import Foundation

/// #3435: looks for several values in one piece after the other; of one thread.
///
/// Which places a value fits is worked out once for 64 places at a time and kept as bits, so it costs the same however
/// often the stretches of two places lie over each other. In a given order each value is taken at the first place behind
/// the one before it; since each is as long wherever it lies, that finds a way whenever there is one. In any order the
/// ways are counted by which values are placed already, with the lowest end for each such set: at most 256 of them.
final class TogetherFinder {
    private let line: ScanTogether
    private let parts: [ScanTogether.Part]
    /// Bytes the values from this one on take at least.
    private let rest: [Int]
    /// The value before that is the very same; -1 for none. Of two such the first is placed first.
    private let twins: [Int]
    private var bytes = UnsafeRawBufferPointer(start: nil, count: 0)
    private var address: UInt64 = 0
    private var bits: [[UInt64]] = []
    private var isKnown: [[Bool]] = []
    /// Where each value was found, in the order of the line.
    private(set) var places: [Int]
    // In any order, for each set of values.
    private var ends: [Int], starts: [Int], lasts: [Int]

    init(_ line: ScanTogether) {
        self.line = line
        parts = line.parts
        var rest = [0]
        for part in line.parts.reversed() { rest.append(rest[rest.count - 1] + part.size) }
        self.rest = rest.reversed()
        twins = line.parts.indices.map { index in line.parts[..<index].lastIndex(of: line.parts[index]) ?? -1 }
        places = [Int](repeating: 0, count: line.parts.count)
        let sets = line.order == .given ? 0 : 1 << line.parts.count
        (ends, starts, lasts) = ([Int](repeating: 0, count: sets), [Int](repeating: 0, count: sets), [Int](repeating: 0, count: sets))
    }

    /// The bytes have to stay until the next call. What lies at `address` is the first of them.
    func begin(_ bytes: UnsafeRawBufferPointer, at address: UInt64) {
        (self.bytes, self.address) = (bytes, address)
        let words = (bytes.count + 63) / 64
        if bits.first?.count == words {
            for index in isKnown.indices { for word in 0..<words { isKnown[index][word] = false } }
        } else {
            bits = parts.map { _ in [UInt64](repeating: 0, count: words) }
            isKnown = parts.map { _ in [Bool](repeating: false, count: words) }
        }
    }

    // MARK: Where one value fits

    private func isStart(_ place: Int) -> Bool { (address + UInt64(place)) % UInt64(line.step) == 0 }

    /// A number of so many bytes at this place.
    private func number(_ place: Int, _ size: Int) -> UInt64 {
        switch size {
        case 1: UInt64(bytes[place])
        case 2: UInt64(bytes.loadUnaligned(fromByteOffset: place, as: UInt16.self))
        case 4: UInt64(bytes.loadUnaligned(fromByteOffset: place, as: UInt32.self))
        default: bytes.loadUnaligned(fromByteOffset: place, as: UInt64.self)
        }
    }

    /// From one place to look at to the next.
    private func stride(_ index: Int) -> Int {
        switch line.order {
        case .given: index == 0 ? line.step : 1
        case .fitting: parts[index].isNumber ? parts[index].size : 1
        case .any: 1
        }
    }

    private func aligned(_ place: Int, _ stride: Int) -> Int {
        let past = Int((address + UInt64(place)) % UInt64(stride))
        return past == 0 ? place : place + stride - past
    }

    /// The bits of 64 places. What could not be read counts as zeros here: the stretch ends before it.
    private func word(_ index: Int, _ word: Int) -> UInt64 {
        if isKnown[index][word] { return bits[index][word] }
        let part = parts[index], size = part.size, step = stride(index)
        let end = min(word * 64 + 64, bytes.count - size + 1)
        let base = word * 64
        var found: UInt64 = 0, place = aligned(base, step)
        switch part.test {
        case .whole(let low, let span):
            let mask = ScanTogether.mask(size)
            while place < end {
                if (number(place, size) &- low) & mask <= span { found |= 1 << UInt64(place - base) }
                place += step
            }
        case .float(let low, let high):
            while place < end {
                let value = Double(bytes.loadUnaligned(fromByteOffset: place, as: Float.self))
                if value >= low, value < high { found |= 1 << UInt64(place - base) }
                place += step
            }
        case .double(let low, let high):
            while place < end {
                let value = bytes.loadUnaligned(fromByteOffset: place, as: Double.self)
                if value >= low, value < high { found |= 1 << UInt64(place - base) }
                place += step
            }
        case .pattern(let pattern):
            guard place < end else { break }
            pattern.find(in: bytes, place..<end + size - 1, starts: end) { hit in
                if (hit - place) % step == 0 { found |= 1 << UInt64(hit - base) }
            }
        case .gap:
            while place < end {
                found |= 1 << UInt64(place - base)
                place += step
            }
        }
        (bits[index][word], isKnown[index][word]) = (found, true)
        return found
    }

    private func fits(_ index: Int, _ place: Int) -> Bool { word(index, place / 64) & 1 << UInt64(place % 64) != 0 }

    /// The first place from here on where this value fits and ends by `end`. With `like` it is one that has to be the same
    /// as the number there.
    private func find(_ index: Int, from: Int, by end: Int, like: Int? = nil) -> Int? {
        let size = parts[index].size, last = end - size
        guard from <= last else { return nil }
        if let like, index == line.again || parts[index].root == line.again {
            let wanted = number(like, size), step = stride(index)
            var place = aligned(from, step)
            while place <= last {
                if number(place, size) == wanted { return place }
                place += step
            }
            return nil
        }
        var at = from / 64, left = word(index, at) & .max << UInt64(from % 64)
        while left == 0 {
            at += 1
            if at * 64 > last { return nil }
            left = word(index, at)
        }
        let place = at * 64 + left.trailingZeroBitCount
        return place <= last ? place : nil
    }

    // MARK: All of them

    /// The places from number `word` * 64 on, 64 of them, at which the first value may stand.
    func starts(_ word: Int) -> UInt64 {
        guard word < bits.first?.count ?? 0 else { return 0 }
        if line.order == .given { return self.word(0, word) }
        var found = parts.indices.reduce(UInt64(0)) { $0 | self.word($1, word) }
        guard found != 0, line.step > 1 else { return found }
        var left = found
        while left != 0 {
            let bit = left.trailingZeroBitCount
            left &= left - 1
            if !isStart(word * 64 + bit) { found &= ~(1 << UInt64(bit)) }
        }
        return found
    }

    /// Whether all of them stand from this place on, the first of them right here, before `good`: there something begins
    /// that could not be read. Then `places` says where.
    func isFound(at place: Int, before good: Int) -> Bool {
        let end = min(place + line.stretch, good, bytes.count)
        guard place < end, isStart(place) else { return false }
        return line.order == .given ? inOrder(place, end) : anyOrder(place, end)
    }

    private func inOrder(_ place: Int, _ end: Int) -> Bool {
        guard fits(0, place), place + rest[0] <= end else { return false }
        places[0] = place
        return inOrder(1, from: place + parts[0].size, end)
    }

    private func inOrder(_ first: Int, from: Int, _ end: Int) -> Bool {
        var from = from
        for index in first..<parts.count {
            let last = end - rest[index + 1]
            if index == line.again {
                // Each number it may have there, until the others fit too.
                while let place = find(index, from: from, by: last) {
                    places[index] = place
                    if inOrder(index + 1, from: place + parts[index].size, end) { return true }
                    from = place + 1
                }
                return false
            }
            if let root = parts[index].root {
                // Where one stands right behind the other this looks at one place.
                guard let place = same(index, as: places[root], from: from, by: last) else { return false }
                places[index] = place
            } else {
                guard let place = find(index, from: from, by: last) else { return false }
                places[index] = place
            }
            from = places[index] + parts[index].size
        }
        return true
    }

    private func same(_ index: Int, as other: Int, from: Int, by end: Int) -> Int? {
        let size = parts[index].size, wanted = number(other, size)
        var place = from
        while place <= end - size {
            if number(place, size) == wanted { return place }
            place += 1
        }
        return nil
    }

    private func anyOrder(_ place: Int, _ end: Int) -> Bool {
        // Most places end here, before any way is counted.
        for index in parts.indices where find(index, from: place, by: end) == nil { return false }
        guard let again = line.again else { return ways(place, end, like: nil) }
        var from = place, seen: [UInt64] = []
        while let other = find(again, from: from, by: end) {
            let value = number(other, parts[again].size)
            if !seen.contains(value) {
                if ways(place, end, like: other) { return true }
                seen.append(value)
            }
            from = other + 1
        }
        return false
    }

    private func ways(_ place: Int, _ end: Int, like: Int?) -> Bool {
        let full = ends.count - 1
        ends[0] = place
        for set in 1...full { ends[set] = .max }
        for set in 0..<full where ends[set] != .max {
            for index in parts.indices where set & 1 << index == 0 {
                if twins[index] >= 0, set & 1 << twins[index] == 0 { continue }
                // One of them stands at the place itself: else the same ones would be found from many places.
                guard let found = find(index, from: ends[set], by: end, like: like), set != 0 || found == place else { continue }
                let next = set | 1 << index
                if found + parts[index].size < ends[next] {
                    (ends[next], starts[next], lasts[next]) = (found + parts[index].size, found, index)
                }
            }
        }
        guard ends[full] != .max else { return false }
        var set = full
        while set != 0 {
            places[lasts[set]] = starts[set]
            set &= ~(1 << lasts[set])
        }
        return true
    }

    // MARK: Values that were found before

    /// Whether the line still says yes with each value at the place it was found at.
    func holds(_ held: [Int]) -> Bool {
        guard held.count == parts.count, let first = held.min(), isStart(first) else { return false }
        var last = first
        for (index, place) in held.enumerated() {
            let part = parts[index]
            if line.order == .given {
                if place < last { return false }
                last = place + part.size
            } else { last = max(last, place + part.size) }
            if part.isGap { continue }
            if let root = part.root, number(place, part.size) != number(held[root], part.size) { return false }
            guard fits(index, place) else { return false }
        }
        return last - first <= line.stretch
    }
}
