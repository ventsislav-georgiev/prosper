import Foundation

/// #3404: guessed fields go into a structure beside those that are there, never in their place. One undo step each.
public extension StructureList {
    /// Where the structure has fields, for `StructureGuess.guess`: from `start` on and `length` bytes far.
    func taken(in id: StructureID, from start: Int64, length: Int) -> [Range<Int64>] {
        let asked = Int128(start)..<Int128(start) + Int128(max(0, length))
        return ranges(in: id).compactMap { range in
            let part = range.clamped(to: asked)
            // An end behind the last offset cannot be said. That one byte is left out here; `addGuesses` looks at it again.
            let high = Int64(exactly: part.upperBound) ?? Int64.max
            guard let low = Int64(exactly: part.lowerBound), low < high else { return nil }
            return low..<high
        }
    }

    /// Adds those that share no byte with a field of the structure. The new ones, in order.
    @discardableResult
    mutating func addGuesses(_ guesses: [StructureGuess], to id: StructureID) throws(StructureRefusal) -> [StructureFieldID] {
        try addGuesses(guesses, to: id, .addFields, within: nil)
    }

    /// The same, but only between the start of the structure and its last field.
    @discardableResult
    mutating func fillGaps(in id: StructureID, with guesses: [StructureGuess]) throws(StructureRefusal) -> [StructureFieldID] {
        try addGuesses(guesses, to: id, .fillGaps, within: gaps(in: id).map { Int128($0.offset)..<Int128($0.offset) + Int128($0.size) })
    }

    private mutating func addGuesses(_ guesses: [StructureGuess], to id: StructureID, _ kind: StructureAct.Kind,
                              within gaps: [Range<Int128>]?) throws(StructureRefusal) -> [StructureFieldID] {
        guard !guesses.isEmpty else { throw .nothingChosen }
        guard model.heads[id] != nil else { throw .noSuchStructure }
        // The structure may have changed since the bytes were read, so it is looked at again. Both rows are in order.
        let there = ranges(in: id)
        var at = 0, gap = 0, new: [StructureField] = [], end = Int128(Int64.min)
        for field in guesses.map(\.field).sorted(by: { $0.offset < $1.offset }) {
            let range = Int128(field.offset)..<Int128(field.offset) + Int128(max(1, field.type.size))
            while at < there.count, there[at].upperBound <= range.lowerBound { at += 1 }
            guard range.lowerBound >= end, at == there.count || there[at].lowerBound >= range.upperBound else { continue }
            if let gaps {
                while gap < gaps.count, gaps[gap].upperBound <= range.lowerBound { gap += 1 }
                guard gap < gaps.count, gaps[gap].lowerBound <= range.lowerBound, gaps[gap].upperBound >= range.upperBound else { continue }
            }
            new.append(field)
            end = range.upperBound
        }
        guard !new.isEmpty else { throw .noGaps }
        return try act(kind, new.count) { model, limits throws(StructureRefusal) in
            guard new.count <= limits.fields else { throw .tooManyFields(limit: limits.fields) }
            return new.map { model.addField($0, to: id) }
        }
    }

    /// What the fields cover, without overlaps, the lowest first.
    private func ranges(in id: StructureID) -> [Range<Int128>] {
        var result: [Range<Int128>] = []
        for range in fields(of: id).map(model.range(of:)).filter({ !$0.isEmpty }).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = result.last, last.upperBound >= range.lowerBound {
                result[result.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                result.append(range)
            }
        }
        return result
    }
}
