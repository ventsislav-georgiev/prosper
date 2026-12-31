import Foundation

/// #3385: the pieces of a search for a text or bytes.
///
/// A hit is a place and, for a text, a form. Both are one number, the "slot": place times the number of forms, plus the
/// form. So the hits of a piece lie in one list or one row of bits, in order, whatever their forms.
extension ScanWork {
    func firstPattern(_ piece: Piece, _ buffer: Buffer) throws(ScanStop) {
        let now = buffer.first(piece.length), forms = rule.patterns.count
        let bad = try read(0..<piece.length, of: piece, into: now)
        var bits = SlotBits(piece.starts * forms), from = 0
        // Between two bad places: what could not be read is zeros in the buffer, and never a hit.
        for end in bad + [piece.length..<piece.length] {
            for (form, pattern) in rule.patterns.enumerated() {
                pattern.find(in: UnsafeRawBufferPointer(now), from..<end.lowerBound, starts: piece.starts) {
                    bits.insert($0 * forms + form)
                }
            }
            from = end.upperBound
        }
        try keepPattern(piece, bits.hits, UnsafeRawBufferPointer(now))
    }

    func nextPattern(_ piece: Piece, _ held: ScanBlock, _ buffer: Buffer, _ oldBuffer: Buffer?) throws(ScanStop) {
        let now = buffer.first(piece.length), old = oldBuffer?.first(held.length), forms = widths.count
        switch held.form {
        case .sparse(let slots, let values):
            let bad = try readPages(of: slots.lazy.map {
                // Cut at the end of the piece: the address space may end there.
                Int($0) / forms..<min(Int($0) / forms + self.readWidth, piece.length)
            }, piece, into: now)
            var test = HeldTest(rule: rule, oldWidths: oldWidths, bits: heldBits, now: UnsafeRawBufferPointer(now), bad: bad)
            var found: [UInt32] = [], kept: [UInt8] = []
            values.withUnsafeBytes { values in
                var at = 0
                for slot in slots {
                    let place = Int(slot) / forms, form = Int(slot) % forms
                    if test.fits(place, form, values.baseAddress.map { $0 + at }) {
                        found.append(slot)
                        kept.append(contentsOf: now[place..<place + widths[form]])
                    }
                    at += oldWidths[form]
                }
            }
            countDropped(test.lost)
            if !found.isEmpty { try add(piece, .sparse(offsets: found, values: kept)) }
        case .dense(let hits, let copy):
            var test = HeldTest(rule: rule, oldWidths: oldWidths, bits: heldBits, now: UnsafeRawBufferPointer(now),
                                bad: try read(0..<piece.length, of: piece, into: now))
            if let old { try loadOld(copy, into: old) }
            var bits = SlotBits(piece.starts * forms)
            hits.forEachOffset { slot in
                let place = slot / forms, form = slot % forms
                if test.fits(place, form, old.map { UnsafeRawPointer($0.baseAddress! + place) }) { bits.insert(slot) }
            }
            countDropped(test.lost)
            try keepPattern(piece, bits.hits, UnsafeRawBufferPointer(now))
        case .typed, .typedDense, .together: preconditionFailure("another search")
        }
    }

    /// Few hits: places and bytes in memory. Many: a bit for each slot, and one copy of the piece in the file, so bytes
    /// that several hits share are kept once.
    private func keepPattern(_ piece: Piece, _ hits: PieceHits, _ now: UnsafeRawBufferPointer) throws(ScanStop) {
        guard hits.count > 0 else { return }
        let forms = widths.count
        guard ScanBlock.isSparse(count: hits.count, slots: hits.slots, width: widths.max() ?? 1) else {
            var copy = OldCopy(of: now)
            try write(&copy, now)
            return try add(piece, .dense(hits, copy))
        }
        var slots: [UInt32] = [], values: [UInt8] = []
        slots.reserveCapacity(hits.count)
        hits.forEachOffset { slot in
            slots.append(UInt32(slot))
            values.append(contentsOf: now[slot / forms..<slot / forms + widths[slot % forms]])
        }
        try add(piece, .sparse(offsets: slots, values: values))
    }
}

/// Asks the held places of one piece, lowest first.
private struct HeldTest {
    let rule: ScanRule
    /// Bytes held for each form.
    let oldWidths: [Int]
    /// Of a run of bits, for each form the bits that matter.
    let masks: [[UInt8]]?
    let now: UnsafeRawBufferPointer
    /// What could not be read, lowest first.
    let bad: [Range<Int>]
    private var next = 0
    /// Held places that could not be read.
    private(set) var lost = 0

    init(rule: ScanRule, oldWidths: [Int], bits: ScanBits?, now: UnsafeRawBufferPointer, bad: [Range<Int>]) {
        (self.rule, self.oldWidths, self.now, self.bad) = (rule, oldWidths, now, bad)
        masks = bits.map { bits in (0..<8).map(bits.masks) }
    }

    /// `old`: the bytes held for this place; there when the rule needs them.
    mutating func fits(_ place: Int, _ form: Int, _ old: UnsafeRawPointer?) -> Bool {
        // Places go up, so a bad range below this one is below all that follow.
        while next < bad.count, bad[next].upperBound <= place { next += 1 }
        let good = min(next < bad.count ? bad[next].lowerBound : .max, now.count) - place, width = oldWidths[form]
        guard good >= width, let base = now.baseAddress else {
            lost += 1
            return false
        }
        switch rule.kind {
        case .same, .changed:
            guard let old else { return false }
            if let mask = masks?[form] {
                let isSame = mask.indices.allSatisfy { (now[place + $0] ^ old.load(fromByteOffset: $0, as: UInt8.self)) & mask[$0] == 0 }
                return isSame == (rule.kind == .same)
            }
            return (memcmp(base + place, old, width) == 0) == (rule.kind == .same)
        default:
            // Another text may be longer than the one before. Where the memory ends before it does, it is not there.
            let pattern = rule.patterns[form]
            return (good >= pattern.count && pattern.fits(base + place)) != rule.isNot
        }
    }
}

/// Hits one by one, in any order.
private struct SlotBits {
    private let slots: Int
    private var words: [UInt64]

    init(_ slots: Int) {
        self.slots = slots
        words = [UInt64](repeating: 0, count: (slots + 63) / 64)
    }

    mutating func insert(_ slot: Int) { words[slot / 64] |= 1 << UInt64(slot % 64) }

    var hits: PieceHits { PieceHits(slots: slots, words: words) }
}
