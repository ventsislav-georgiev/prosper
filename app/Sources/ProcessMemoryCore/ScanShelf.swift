import Foundation

/// #3458: the results of one search that are still kept, the oldest first and the present one last. Results never change, so each is
/// only held here. Its lock is taken last: nothing in here asks for another one.
final class ScanShelf: @unchecked Sendable {
    enum Place { case first, next, again }
    private struct Entry { let number: Int, result: ScanResult }

    /// More than this many are of no use in a list.
    static let most = 100
    /// #3600: of all sets of one tool together: each may hold a file open, and macOS gives a program 256. Every set keeps its last two in any case.
    static let mostOfAll = 160

    private let lock = NSLock()
    private var entries: [Entry] = []
    /// The first search of these; it may have been dropped.
    private var firstNumber = 0
    /// Every finished search has the next number, from 1 on. None comes twice, also not after a step back.
    private var lastNumber = 0
    private var canGoBack = false
    private var dropped: [Int] = []

    var current: ScanResult? { lock.withLock { entries.last?.result } }
    var numbers: [Int] { lock.withLock { entries.map(\.number) } }
    /// What `undo` goes back to.
    var back: ScanResult? { lock.withLock { canGoBack ? entries.dropLast().last?.result : nil } }

    func result(_ number: Int) -> ScanResult? { lock.withLock { entries.first { $0.number == number }?.result } }

    /// `again`: in place of the present one, under its number. Gives back what is held no more, for the caller to free.
    func put(_ result: ScanResult, _ place: Place) -> [ScanResult] {
        lock.withLock {
            var freed: [ScanResult] = [], number = lastNumber + 1
            switch place {
            case .first:
                (freed, entries, dropped) = (entries.map(\.result), [], [])
                firstNumber = number
            case .next: break
            case .again:
                if let old = entries.popLast() {
                    freed = [old.result]
                    number = old.number
                }
            }
            entries.append(Entry(number: number, result: result))
            lastNumber = max(lastNumber, number)
            canGoBack = place != .first
            return freed
        }
    }

    func undo() -> ScanResult? {
        lock.withLock {
            guard canGoBack, entries.count > 1 else { return nil }
            canGoBack = false
            return entries.removeLast().result
        }
    }

    func clear() -> [ScanResult] {
        lock.withLock {
            defer { (entries, dropped, canGoBack) = ([], [], false) }
            return entries.map(\.result)
        }
    }

    /// What counts beside a next search that runs. The step for undo may still lie beside it: it ends with this search.
    var counted: (disk: UInt64, memory: Int) {
        lock.withLock { Self.sum(entries.enumerated().filter { !canGoBack || $0.offset != entries.count - 2 }.map(\.element)) }
    }

    /// #3600: what counts for the other sets: all of it.
    var held: ScanBeside {
        lock.withLock {
            let sum = Self.sum(entries)
            return ScanBeside(disk: sum.disk, memory: sum.memory, kept: entries.count)
        }
    }

    private static func sum(_ entries: [Entry]) -> (disk: UInt64, memory: Int) {
        // Each is within the limits, and there are a hundred at most.
        entries.reduce((0, 0)) { ($0.0 + $1.result.diskBytes, $0.1 + $1.result.memoryBytes) }
    }

    /// Lets go of one to make room: the oldest, the first search only when no other is left. Never the present one, the step
    /// back, or the one `chosen` that is being compared with. Nil: there is none to let go of.
    func drop(chosen: Int?) -> ScanResult? { lock.withLock { drop(chosen, isInUse: true) } }

    private func drop(_ chosen: Int?, isInUse: Bool) -> ScanResult? {
        let old = entries.dropLast(canGoBack ? 2 : 1)
        let index = old.firstIndex { $0.number != firstNumber && $0.number != chosen }
            ?? old.firstIndex { $0.number != firstNumber && !isInUse } ?? old.firstIndex { !isInUse || $0.number != chosen }
        guard let index else { return nil }
        let entry = entries.remove(at: index)
        dropped.append(entry.number)
        return entry.result
    }

    /// After a search: all that is kept fits the limits, or only the last two are left, and the chosen one while it is `isInUse`.
    /// #3600: with what lies `beside`, which can be over the limits by itself: this search and its step back were kept in any case.
    func trim(_ limits: ScanLimits, beside: ScanBeside = ScanBeside(), chosen: Int?, isInUse: Bool = false) -> [ScanResult] {
        let disk = limits.disk - min(limits.disk, beside.disk), memory = max(0, limits.memory - beside.memory)
        let most = min(Self.most, max(0, Self.mostOfAll - beside.kept))
        return lock.withLock {
            var freed: [ScanResult] = []
            while true {
                let all = Self.sum(entries)
                guard all.disk > disk || all.memory > memory || entries.count > most,
                      let one = drop(chosen, isInUse: isInUse) else { return freed }
                freed.append(one)
            }
        }
    }

    /// The numbers dropped for room since this was last asked.
    func takeDropped() -> [Int] {
        lock.withLock {
            defer { dropped = [] }
            return dropped
        }
    }
}

// MARK: - the values of an earlier search

extension ScanResult {
    /// The block of this piece. Later results hold only pieces that earlier ones hold.
    func block(at address: UInt64) -> ScanBlock? {
        var low = 0, high = blocks.count
        while low < high {
            let middle = (low + high) / 2
            if blocks[middle].address < address { low = middle + 1 } else { high = middle }
        }
        return low < blocks.count && blocks[low].address == address ? blocks[low] : nil
    }
}

extension ScanBlock {
    /// The hits here that a later block of the same piece still holds, with their values from here. A new block that points to
    /// the same bytes in the file.
    func narrowed(to later: ScanBlock) -> ScanBlock {
        let form: Form = switch self.form {
        case .sparse(let offsets, let values): Self.few(offsets, values, later, widths: nil)
        case .dense(let hits, let copy): .dense(hits.narrowed(to: later), copy)
        case .typed(let offsets, let types, let values): Self.fewTyped(offsets, types, values, later)
        case .typedDense(let places, let groups, let copy): .typedDense(places.narrowed(to: later), groups.flatMap { $0.narrowed(to: later) }, copy)
        case .together(let hits):
            .together(hits.kept(Self.indices(of: hits.places, in: later)))
        }
        return ScanBlock(address: address, starts: starts, length: length, form: form)
    }

    /// Of a text, whose forms have other lengths.
    func narrowed(to later: ScanBlock, widths: [Int]) -> ScanBlock {
        guard case .sparse(let offsets, let values) = form else { return narrowed(to: later) }
        return ScanBlock(address: address, starts: starts, length: length, form: Self.few(offsets, values, later, widths: widths))
    }

    private static func few(_ offsets: [UInt32], _ values: [UInt8], _ later: ScanBlock, widths: [Int]?) -> Form {
        let kept = indices(of: offsets, in: later)
        let widths = widths ?? [offsets.isEmpty ? 0 : values.count / offsets.count]
        var next = kept[...], at = 0, places: [UInt32] = [], bytes: [UInt8] = []
        for (index, offset) in offsets.enumerated() {
            let width = widths[Int(offset) % widths.count]
            if next.first == index {
                next.removeFirst()
                places.append(offset)
                bytes.append(contentsOf: values[at..<at + width])
            }
            at += width
        }
        return .sparse(offsets: places, values: bytes)
    }

    private static func fewTyped(_ offsets: [UInt32], _ types: [UInt16], _ values: [UInt8], _ later: ScanBlock) -> Form {
        var places: [UInt32] = [], left: [UInt16] = [], bytes: [UInt8] = [], at = 0
        for index in indices(of: offsets, in: later) {
            var still = types[index]
            switch later.form {
            case .typed(let others, let all, _):
                while at < others.count, others[at] < offsets[index] { at += 1 }
                if at < others.count { still &= all[at] }
            case .typedDense(_, let groups, _): still &= TypeHits.types(at: Int(offsets[index]), in: groups)
            case .sparse, .dense, .together: break
            }
            places.append(offsets[index])
            left.append(still)
            bytes.append(contentsOf: values[index * 8..<index * 8 + 8])
        }
        return .typed(offsets: places, types: left, values: bytes)
    }

    /// Which of these places `later` holds. Both go up.
    private static func indices(of places: [UInt32], in later: ScanBlock) -> [Int] {
        switch later.form {
        case .dense(let hits, _), .typedDense(let hits, _, _):
            return places.indices.filter { hits.has(offset: Int(places[$0])) }
        case .sparse(let others, _), .typed(let others, _, _): return indices(of: places, in: others)
        case .together(let hits): return indices(of: places, in: hits.places)
        }
    }

    private static func indices(of places: [UInt32], in others: [UInt32]) -> [Int] {
        var at = 0
        return places.indices.filter { index in
            while at < others.count, others[at] < places[index] { at += 1 }
            return at < others.count && others[at] == places[index]
        }
    }
}

extension PieceHits {
    fileprivate func narrowed(to later: ScanBlock) -> PieceHits {
        switch later.form {
        case .dense(let hits, _), .typedDense(let hits, _, _):
            var kept = self
            kept.keep(in: hits)
            return kept
        case .sparse(let places, _), .typed(let places, _, _): return only(places)
        case .together: return self
        }
    }

    /// The hits at these places alone, which go up.
    fileprivate func only(_ places: some Sequence<UInt32>) -> PieceHits {
        var kept = self, from = 0
        for place in places where Int(place) % step == 0 {
            let slot = Int(place) / step
            kept.remove(from..<slot)
            from = slot + 1
        }
        if from < slots { kept.remove(from..<slots) }
        return kept
    }
}

extension TypeHits {
    /// More than one when a later search found the types of this group at different places.
    fileprivate func narrowed(to later: ScanBlock) -> [TypeHits] {
        switch later.form {
        case .typedDense(_, let groups, _):
            return groups.compactMap { group in
                guard group.types & types != 0 else { return nil }
                var kept = hits
                kept.keep(in: group.hits)
                return kept.count > 0 ? TypeHits(types: group.types & types, hits: kept) : nil
            }
        case .typed(let offsets, let all, _):
            return (0..<16).map { UInt16(1) << $0 }.filter { types & $0 != 0 }.compactMap { bit in
                let kept = hits.only(zip(offsets, all).lazy.filter { $1 & bit != 0 }.map(\.0))
                return kept.count > 0 ? TypeHits(types: bit, hits: kept) : nil
            }
        case .sparse, .dense, .together: return [self]
        }
    }
}
