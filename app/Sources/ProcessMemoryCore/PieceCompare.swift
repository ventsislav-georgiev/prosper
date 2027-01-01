import Foundation

/// The hits of one piece: one bit per slot, slot 0 in the lowest bit of the first word. Slot n starts at byte
/// n * step of the piece. `all` (nothing compared, every slot kept) has no words.
public struct PieceHits: Equatable, Sendable {
    public private(set) var slots = 0
    public private(set) var step = 1
    public private(set) var count = 0
    public private(set) var isAll = false
    /// Bits beyond the last slot are 0. Empty when `isAll`.
    public private(set) var words: [UInt64] = []

    public init() {}

    /// Calls `body` with the byte offset of each hit, lowest first.
    public func forEachOffset(_ body: (Int) -> Void) {
        if isAll {
            for slot in 0..<slots { body(slot * step) }
            return
        }
        for (index, word) in words.enumerated() {
            var left = word
            while left != 0 {
                body((index * 64 + left.trailingZeroBitCount) * step)
                left &= left - 1
            }
        }
    }

    public func offsets() -> [Int] {
        var result: [Int] = []
        result.reserveCapacity(count)
        forEachOffset { result.append($0) }
        return result
    }

    /// Whether the slot that starts at this byte is a hit.
    func has(offset: Int) -> Bool {
        let slot = offset / step
        guard offset % step == 0, slot < slots else { return false }
        return isAll || words[slot / 64] & 1 << UInt64(slot % 64) != 0
    }

    /// Takes the hits in `range` out and gives how many there were.
    @discardableResult
    mutating func remove(_ range: Range<Int>) -> Int {
        let range = range.clamped(to: 0..<slots)
        guard !range.isEmpty else { return 0 }
        if isAll {
            isAll = false
            words = [UInt64](repeating: .max, count: slots / 64 + (slots % 64 == 0 ? 0 : 1))
            if slots % 64 != 0 { words[words.count - 1] = (1 << UInt64(slots % 64)) - 1 }
        }
        let before = count
        for index in range.lowerBound / 64...(range.upperBound - 1) / 64 {
            let low = max(range.lowerBound - index * 64, 0), high = min(range.upperBound - index * 64, 64)
            let mask = (UInt64.max >> UInt64(64 - (high - low))) << UInt64(low)
            count -= (words[index] & mask).nonzeroBitCount
            words[index] &= ~mask
        }
        return before - count
    }

    /// Keeps only hits that `held` has too. Both are of the same piece and step.
    mutating func keep(in held: PieceHits) {
        precondition(slots == held.slots && step == held.step)
        if held.isAll { return }
        if isAll {
            self = held
            return
        }
        var found = 0
        for index in words.indices {
            words[index] &= held.words[index]
            found += words[index].nonzeroBitCount
        }
        count = found
    }

    /// Hits found another way: one bit per slot, step 1, none beyond the last.
    init(slots: Int, words: [UInt64]) {
        (self.slots, self.words) = (slots, words)
        count = words.reduce(0) { $0 + $1.nonzeroBitCount }
    }

    /// Each slot that was no hit is one now, and the other way round.
    fileprivate mutating func turnRound() {
        for index in words.indices { words[index] = ~words[index] }
        if slots % 64 != 0, let last = words.indices.last { words[last] &= (1 << UInt64(slots % 64)) - 1 }
        count = slots - count
    }

    fileprivate mutating func keepAll(slots: Int, step: Int) {
        (self.slots, self.step, count, isAll, words) = (slots, step, slots, true, [])
    }

    /// #3484: a formula gives 64 slots at a time itself. It may take a hundred times as long as another rule, so it asks in
    /// between whether it is still wanted; when not, the rest of the slots says nothing.
    fileprivate mutating func fill(slots: Int, step: Int, _ run: inout FormulaRun, _ isWanted: () -> Bool) {
        (self.slots, self.step, isAll, count) = (slots, step, false, 0)
        let needed = slots / 64 + (slots % 64 == 0 ? 0 : 1)
        if words.count != needed { words = [UInt64](repeating: 0, count: needed) }
        for index in 0..<needed {
            if index % 64 == 0, !isWanted() {
                for rest in index..<needed { words[rest] = 0 }
                return
            }
            words[index] = run.hits(from: index * 64, count: min(64, slots - index * 64))
            count += words[index].nonzeroBitCount
        }
    }

    /// `usual` is the size of the type: a step the compiler knows makes the loop several times faster.
    @inline(__always)
    fileprivate mutating func fill(slots: Int, step: Int, usual: Int, _ fits: (Int) -> Bool) {
        if step == usual {
            fill(slots: slots, step: step, stride: usual, fits)
        } else {
            fill(slots: slots, step: step, stride: step, fits)
        }
    }

    /// The hot loop. Per 64 slots it first asks "any hit at all?", which the compiler turns into vector code, and
    /// makes the bits only then. Allocates only when the piece has another number of slots than the one before.
    @inline(__always)
    private mutating func fill(slots: Int, step: Int, stride: Int, _ fits: (Int) -> Bool) {
        (self.slots, self.step, isAll) = (slots, step, false)
        let needed = slots / 64 + (slots % 64 == 0 ? 0 : 1)
        if words.count != needed { words = [UInt64](repeating: 0, count: needed) }
        var found = 0
        words.withUnsafeMutableBufferPointer { words in
            for index in 0..<(slots / 64) {
                let base = index &* 64 &* stride
                var any: UInt8 = 0
                for slot in 0..<64 { any |= fits(base &+ slot &* stride) ? 1 : 0 }
                var word: UInt64 = 0
                if any != 0 {
                    for slot in 0..<64 { word |= (fits(base &+ slot &* stride) ? 1 : 0) &<< UInt64(slot) }
                    found &+= word.nonzeroBitCount
                }
                words[index] = word
            }
            if slots % 64 != 0 {
                let index = slots / 64
                var word: UInt64 = 0
                for slot in 0..<(slots % 64) where fits((index &* 64 &+ slot) &* stride) { word |= 1 &<< UInt64(slot) }
                found &+= word.nonzeroBitCount
                words[index] = word
            }
        }
        count = found
    }
}

public enum PieceFault: Error, Equatable, Sendable {
    /// The step is below 1.
    case badStep
    /// The rule compares with the last scan, and its bytes are missing or end before the last slot.
    case noOldBytes
}

/// Compares every slot of one piece of memory with a rule.
public enum PieceCompare {
    /// How many slots start in the first `starts` bytes and end inside `bytes`.
    public static func slots(bytes: Int, starts: Int, size: Int, step: Int) -> Int {
        guard step >= 1, size >= 1, bytes >= size, starts >= 1 else { return 0 }
        return min(starts - 1, bytes - size) / step + 1
    }

    /// `piece` holds the bytes now, `old` the same place at the last scan. With a step below the size of a value the
    /// piece is read `size - 1` bytes longer than its own part, and `starts` is that own part: a value over the border
    /// is then found here and not again in the next piece. The own part should be a multiple of `step`.
    /// `step` nil means the size of the type. `hits` is overwritten; hand the same one in again to save its memory.
    /// `isWanted` is asked while a formula runs, every 4,096 slots; after a no `hits` is not whole and must not be used.
    public static func run(_ rule: ScanRule, piece: UnsafeRawBufferPointer, old: UnsafeRawBufferPointer? = nil,
                           starts: Int? = nil, step: Int? = nil, into hits: inout PieceHits,
                           isWanted: () -> Bool = { true }) throws(PieceFault) {
        let size = rule.type.size
        let step = step ?? size
        guard step >= 1 else { throw .badStep }
        let slots = Self.slots(bytes: piece.count, starts: starts ?? piece.count, size: size, step: step)
        if rule.needsOldBytes {
            guard let old, slots == 0 || old.count >= (slots - 1) * step + size else { throw .noOldBytes }
        }
        if rule.kind == .unknown { return hits.keepAll(slots: slots, step: step) }
        guard slots > 0, let now = piece.baseAddress else {
            return hits.fill(slots: 0, step: step, usual: size) { _ in false }
        }
        // Read only by the rules that need it, and those have it (checked above).
        let area = Area(now: now, before: old?.baseAddress ?? now, slots: slots, step: step)
        if let formula = rule.formula {
            var run = FormulaRun(formula, now: area.now, before: area.before, step: step)
            return hits.fill(slots: slots, step: step, &run, isWanted)
        }
        if let share = rule.share { shares(rule, share, area, &hits) } else { numbers(rule, area, &hits) }
        // After the loops, so they know nothing of it and cost what they did.
        guard rule.isNot else { return }
        hits.turnRound()
        guard rule.type.isDecimal || rule.share != nil else { return }
        // Where the rule had no answer, its opposite has none.
        var answered = PieceHits()
        answers(rule, area, &answered)
        hits.keep(in: answered)
    }

    private static func numbers(_ rule: ScanRule, _ area: Area, _ hits: inout PieceHits) {
        switch rule.type {
        case .int8: whole(rule, area, Int8.self, UInt8.self, &hits)
        case .uint8: whole(rule, area, UInt8.self, UInt8.self, &hits)
        case .int16: whole(rule, area, Int16.self, UInt16.self, &hits)
        case .uint16: whole(rule, area, UInt16.self, UInt16.self, &hits)
        case .int32: whole(rule, area, Int32.self, UInt32.self, &hits)
        case .uint32: whole(rule, area, UInt32.self, UInt32.self, &hits)
        case .int64: whole(rule, area, Int64.self, UInt64.self, &hits)
        case .uint64: whole(rule, area, UInt64.self, UInt64.self, &hits)
        case .float: decimal(rule, area, Float.self, UInt32.self, &hits) { Float($0) }
        case .double: decimal(rule, area, Double.self, UInt64.self, &hits) { $0 }
        }
    }

    private struct Area {
        let now: UnsafeRawPointer
        let before: UnsafeRawPointer
        let slots: Int
        let step: Int
    }

    /// One loop per type, rule and usual step: the rule is chosen here, outside of the loop.
    @inline(__always)
    private static func each<T: BitwiseCopyable>(_ area: Area, _ hits: inout PieceHits, _: T.Type, _ fits: (T) -> Bool) {
        let now = area.now
        hits.fill(slots: area.slots, step: area.step, usual: MemoryLayout<T>.size) { offset in
            fits(now.loadUnaligned(fromByteOffset: offset, as: T.self))
        }
    }

    /// The same with the value of the last scan as the second argument.
    @inline(__always)
    private static func pairs<T: BitwiseCopyable>(_ area: Area, _ hits: inout PieceHits, _: T.Type,
                                                  _ fits: (T, T) -> Bool) {
        let now = area.now, before = area.before
        hits.fill(slots: area.slots, step: area.step, usual: MemoryLayout<T>.size) { offset in
            fits(now.loadUnaligned(fromByteOffset: offset, as: T.self), before.loadUnaligned(fromByteOffset: offset, as: T.self))
        }
    }

    // MARK: Percent, and what "not" leaves out

    private static func shares(_ rule: ScanRule, _ share: ScanShare, _ area: Area, _ hits: inout PieceHits) {
        switch rule.type {
        case .int8: wholeShare(rule.kind, share, area, Int8.self, &hits)
        case .uint8: wholeShare(rule.kind, share, area, UInt8.self, &hits)
        case .int16: wholeShare(rule.kind, share, area, Int16.self, &hits)
        case .uint16: wholeShare(rule.kind, share, area, UInt16.self, &hits)
        case .int32: wholeShare(rule.kind, share, area, Int32.self, &hits)
        case .uint32: wholeShare(rule.kind, share, area, UInt32.self, &hits)
        case .int64: wholeShare(rule.kind, share, area, Int64.self, &hits)
        case .uint64: wholeShare(rule.kind, share, area, UInt64.self, &hits)
        case .float: decimalShare(rule.kind, share, area, Float.self, &hits) { Double($0) }
        case .double: decimalShare(rule.kind, share, area, Double.self, &hits) { $0 }
        }
    }

    private static func wholeShare<T: FixedWidthInteger & BitwiseCopyable>(
        _ kind: RuleKind, _ share: ScanShare, _ area: Area, _: T.Type, _ hits: inout PieceHits
    ) {
        pairs(area, &hits, T.self) { now, old in
            guard old != 0, kind == .between || (kind == .upBy ? now > old : now < old) else { return false }
            // The higher less the lower fits the type without its sign, whatever the two are.
            let high = T.Magnitude(truncatingIfNeeded: max(now, old)), low = T.Magnitude(truncatingIfNeeded: min(now, old))
            return share.holds(Double(high &- low), of: Double(old.magnitude))
        }
    }

    private static func decimalShare<T: BinaryFloatingPoint & BitwiseCopyable>(
        _ kind: RuleKind, _ share: ScanShare, _ area: Area, _: T.Type, _ hits: inout PieceHits, _ wide: (T) -> Double
    ) {
        let digit = wide(T.ulpOfOne)
        pairs(area, &hits, T.self) { now, old in
            guard now.isFinite, old.isFinite, old != 0, kind == .between || (kind == .upBy ? now > old : now < old) else {
                return false
            }
            var now = wide(now), old = wide(old)
            // Near the end of the type the change alone could be too large for it.
            if max(abs(now), abs(old)) > 0x1p900 { (now, old) = (now * 0x1p-200, old * 0x1p-200) }
            return share.holds(abs(now - old), of: abs(old), play: max(abs(now), abs(old)) * digit)
        }
    }

    /// The slots of which the rule says yes or no.
    private static func answers(_ rule: ScanRule, _ area: Area, _ hits: inout PieceHits) {
        switch rule.type {
        case .float: decimalAnswers(rule, area, Float.self, &hits)
        case .double: decimalAnswers(rule, area, Double.self, &hits)
        // Only percent asks: an old value of 0 has no share.
        case .int8, .uint8: pairs(area, &hits, UInt8.self) { $1 != 0 }
        case .int16, .uint16: pairs(area, &hits, UInt16.self) { $1 != 0 }
        case .int32, .uint32: pairs(area, &hits, UInt32.self) { $1 != 0 }
        case .int64, .uint64: pairs(area, &hits, UInt64.self) { $1 != 0 }
        }
    }

    private static func decimalAnswers<T: BinaryFloatingPoint & BitwiseCopyable>(
        _ rule: ScanRule, _ area: Area, _: T.Type, _ hits: inout PieceHits
    ) {
        if rule.isPercent {
            pairs(area, &hits, T.self) { $0.isFinite && $1.isFinite && $1 != 0 }
        } else if rule.needsOldBytes {
            pairs(area, &hits, T.self) { !$0.isNaN && !$1.isNaN }
        } else {
            each(area, &hits, T.self) { !$0.isNaN }
        }
    }

    private static func whole<T: FixedWidthInteger & BitwiseCopyable, Bits: FixedWidthInteger & BitwiseCopyable>(
        _ rule: ScanRule, _ area: Area, _: T.Type, _: Bits.Type, _ hits: inout PieceHits
    ) {
        // The rule read its numbers for this type, so they fit it.
        func typed(_ value: TypedValue?) -> T {
            guard case .whole(let number)? = value?.number else { return 0 }
            return T(truncatingIfNeeded: number)
        }
        let a = typed(rule.first), b = typed(rule.second)
        switch rule.kind {
        case .exact: each(area, &hits, T.self) { $0 == a }
        case .more: each(area, &hits, T.self) { $0 > a }
        case .less: each(area, &hits, T.self) { $0 < a }
        case .between:
            let low = min(a, b), high = max(a, b)
            each(area, &hits, T.self) { $0 >= low && $0 <= high }
        case .same: pairs(area, &hits, Bits.self) { $0 == $1 }
        case .changed: pairs(area, &hits, Bits.self) { $0 != $1 }
        case .up: pairs(area, &hits, T.self) { $0 > $1 }
        case .down: pairs(area, &hits, T.self) { $0 < $1 }
        // A sum outside the type is no hit; it never goes round to the other end.
        case .upBy: pairs(area, &hits, T.self) { now, before in
            let (sum, over) = before.addingReportingOverflow(a)
            return !over && now == sum
        }
        case .downBy: pairs(area, &hits, T.self) { now, before in
            let (rest, over) = before.subtractingReportingOverflow(a)
            return !over && now == rest
        }
        // Without its formula it finds nothing; the session refuses it.
        case .formula: each(area, &hits, T.self) { _ in false }
        case .unknown: break
        }
    }

    private static func decimal<T: BinaryFloatingPoint & BitwiseCopyable, Bits: FixedWidthInteger & BitwiseCopyable>(
        _ rule: ScanRule, _ area: Area, _: T.Type, _: Bits.Type, _ hits: inout PieceHits, _ narrow: (Double) -> T
    ) {
        func typed(_ value: TypedValue?) -> (value: T, low: T, high: T) {
            guard case .decimal(let number, let finds)? = value?.number else { return (0, 0, 0) }
            return (narrow(number), narrow(finds.low), narrow(finds.high))
        }
        let a = typed(rule.first), b = typed(rule.second)
        let value = a.value, low = a.low, high = a.high
        // "Not a number" makes each of these compares false, on either side.
        switch rule.kind {
        case .exact: each(area, &hits, T.self) { $0 >= low && $0 < high }
        case .more: each(area, &hits, T.self) { $0 > value }
        case .less: each(area, &hits, T.self) { $0 < value }
        case .between:
            let from = min(value, b.value), to = max(value, b.value)
            each(area, &hits, T.self) { $0 >= from && $0 <= to }
        // Bits, not numbers: infinity is the same as infinity, minus zero is not zero.
        case .same: pairs(area, &hits, Bits.self) { $0 == $1 }
        case .changed: pairs(area, &hits, Bits.self) { $0 != $1 }
        case .up: pairs(area, &hits, T.self) { $0 > $1 }
        case .down: pairs(area, &hits, T.self) { $0 < $1 }
        // The difference, to as many digits as typed.
        case .upBy: pairs(area, &hits, T.self) { let by = $0 - $1; return by >= low && by < high }
        case .downBy: pairs(area, &hits, T.self) { let by = $1 - $0; return by >= low && by < high }
        case .formula: each(area, &hits, T.self) { _ in false }
        case .unknown: break
        }
    }
}
