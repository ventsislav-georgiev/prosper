import Foundation

/// The steps of a formula over the places of one piece, 64 at a time: each step does its one thing to a whole row, which the
/// compiler turns into vector code. Its room is made once for a piece, and each thread has its own. Any bytes may come: no
/// step can trap, and a place where one has no answer is kept in `lost`.
struct FormulaRun: ~Copyable {
    private static let width = 64

    private let formula: ScanFormula
    private let now: UnsafeRawPointer, before: UnsafeRawPointer
    private let step: Int
    /// `rows` times 64 numbers, as bits.
    private let numbers: UnsafeMutablePointer<UInt64>
    /// A bit for each place.
    private let answers: UnsafeMutablePointer<UInt64>
    /// 64 bytes, each 0 or 1: what one step says of each place.
    private let marks: UnsafeMutablePointer<UInt8>
    private var lost: UInt64 = 0

    /// `before` is read only by a formula that asks for it.
    init(_ formula: ScanFormula, now: UnsafeRawPointer, before: UnsafeRawPointer, step: Int) {
        (self.formula, self.now, self.before, self.step) = (formula, now, before, step)
        numbers = .allocate(capacity: formula.rows * Self.width)
        answers = .allocate(capacity: max(1, formula.answers))
        marks = .allocate(capacity: Self.width)
        numbers.initialize(repeating: 0, count: formula.rows * Self.width)
        answers.initialize(repeating: 0, count: max(1, formula.answers))
        marks.initialize(repeating: 0, count: Self.width)
        for (index, bits) in formula.numbers.enumerated() {
            row(ScanFormula.firstTyped + index).update(repeating: bits, count: Self.width)
        }
    }

    deinit {
        numbers.deallocate()
        answers.deallocate()
        marks.deallocate()
    }

    private func row(_ number: Int) -> UnsafeMutablePointer<UInt64> { numbers + number * Self.width }

    /// The hits among `count` places from this one on, 64 at most, the first in the lowest bit.
    mutating func hits(from slot: Int, count: Int) -> UInt64 {
        lost = 0
        load(now, slot, count, ScanFormula.valueRow)
        if formula.usesBefore { load(before, slot, count, ScanFormula.beforeRow) }
        for step in formula.steps {
            switch step.act {
            case .both: answers[step.to] = answers[step.a] & answers[step.b]
            case .either: answers[step.to] = answers[step.a] | answers[step.b]
            case .turned: answers[step.to] = ~answers[step.a]
            default:
                switch step.how {
                case .signed: whole(step, Int64.self)
                case .unsigned: whole(step, UInt64.self)
                case .decimal: decimal(step)
                }
            }
        }
        return answers[0] & ~lost & (count < 64 ? (1 << UInt64(count)) - 1 : .max)
    }

    /// #3539: what a formula that gives a number makes of the first place, as bits; nil where a step has no answer.
    mutating func number(in number: Int) -> UInt64? {
        _ = hits(from: 0, count: 1)
        return lost & 1 == 0 ? row(number)[0] : nil
    }

    // MARK: Loading

    private mutating func load(_ bytes: UnsafeRawPointer, _ slot: Int, _ count: Int, _ to: Int) {
        let bytes = bytes + slot * step, row = row(to)
        switch formula.type {
        case .int8: fill(row, bytes, count, Int8.self) { UInt64(bitPattern: Int64($0)) }
        case .uint8: fill(row, bytes, count, UInt8.self) { UInt64($0) }
        case .int16: fill(row, bytes, count, Int16.self) { UInt64(bitPattern: Int64($0)) }
        case .uint16: fill(row, bytes, count, UInt16.self) { UInt64($0) }
        case .int32: fill(row, bytes, count, Int32.self) { UInt64(bitPattern: Int64($0)) }
        case .uint32: fill(row, bytes, count, UInt32.self) { UInt64($0) }
        case .int64, .uint64: fill(row, bytes, count, UInt64.self) { $0 }
        case .float:
            fill(row, bytes, count, Float.self) { Double($0).bitPattern }
            loseWhatIsNoNumber(row)
        case .double:
            fill(row, bytes, count, Double.self) { $0.bitPattern }
            loseWhatIsNoNumber(row)
        }
    }

    /// What lies beyond the last place is 0.
    @inline(__always)
    private func fill<T: BitwiseCopyable>(_ row: UnsafeMutablePointer<UInt64>, _ bytes: UnsafeRawPointer, _ count: Int, _: T.Type,
                                          _ bits: (T) -> UInt64) {
        if step == MemoryLayout<T>.size {
            // A step the compiler knows, as in `PieceHits`.
            for index in 0..<count { row[index] = bits(bytes.loadUnaligned(fromByteOffset: index &* MemoryLayout<T>.size, as: T.self)) }
        } else {
            for index in 0..<count { row[index] = bits(bytes.loadUnaligned(fromByteOffset: index &* step, as: T.self)) }
        }
        for index in count..<Self.width { row[index] = 0 }
    }

    private mutating func loseWhatIsNoNumber(_ row: UnsafeMutablePointer<UInt64>) {
        for index in 0..<Self.width { marks[index] = Double(bitPattern: row[index]).isNaN ? 1 : 0 }
        lost |= marked
    }

    /// The marks as bits: eight bytes of 0 or 1 at once, moved together by one multiplication.
    private var marked: UInt64 {
        let eights = UnsafeRawPointer(marks)
        var bits: UInt64 = 0
        for index in 0..<8 {
            let eight = UInt64(littleEndian: eights.loadUnaligned(fromByteOffset: index &* 8, as: UInt64.self))
            bits |= ((eight &* 0x0102_0408_1020_4080) >> 56) << UInt64(index &* 8)
        }
        return bits
    }

    // MARK: Whole numbers

    /// `body` gives the result and whether there is none.
    @inline(__always)
    private mutating func each<T: FixedWidthInteger>(_ step: ScanFormula.Step, _: T.Type, _ body: (T, T) -> (T, Bool)) {
        let a = row(step.a), b = row(step.b), to = row(step.to)
        for index in 0..<Self.width {
            let (result, isLost) = body(T(truncatingIfNeeded: a[index]), T(truncatingIfNeeded: b[index]))
            to[index] = UInt64(truncatingIfNeeded: result)
            marks[index] = isLost ? 1 : 0
        }
        lost |= marked
    }

    @inline(__always)
    private func ask<T: FixedWidthInteger>(_ step: ScanFormula.Step, _: T.Type, _ body: (T, T) -> Bool) {
        let a = row(step.a), b = row(step.b)
        for index in 0..<Self.width { marks[index] = body(T(truncatingIfNeeded: a[index]), T(truncatingIfNeeded: b[index])) ? 1 : 0 }
        answers[step.to] = marked
    }

    @inline(__always)
    private mutating func whole<T: FixedWidthInteger>(_ step: ScanFormula.Step, _: T.Type) {
        switch step.act {
        case .add: each(step, T.self) { $0.addingReportingOverflow($1) }
        case .subtract: each(step, T.self) { $0.subtractingReportingOverflow($1) }
        case .multiply: each(step, T.self) { $0.multipliedReportingOverflow(by: $1) }
        // By zero, and the lowest by -1, is told as an overflow.
        case .divide: each(step, T.self) { $0.dividedReportingOverflow(by: $1) }
        // By -1 nothing is left over, also of the lowest, for which the division itself would be too large.
        case .remainder:
            each(step, T.self) { T.isSigned && $1 == ~0 ? (0, false) : $0.remainderReportingOverflow(dividingBy: $1) }
        case .negate: each(step, T.self) { a, _ in T.zero.subtractingReportingOverflow(a) }
        case .size: each(step, T.self) { a, _ in a < 0 ? T.zero.subtractingReportingOverflow(a) : (a, false) }
        case .lower: each(step, T.self) { ($1 < $0 ? $1 : $0, false) }
        case .higher: each(step, T.self) { ($1 > $0 ? $1 : $0, false) }
        case .bitAnd: each(step, T.self) { ($0 & $1, false) }
        case .bitOr: each(step, T.self) { ($0 | $1, false) }
        case .bitXor: each(step, T.self) { ($0 ^ $1, false) }
        case .shiftUp:
            each(step, T.self) { a, places in
                let moved = a &<< places
                return (moved, places < 0 || places > 63 || moved &>> places != a)
            }
        case .shiftDown: each(step, T.self) { a, places in (a &>> places, places < 0 || places > 63) }
        case .widen:
            let a = row(step.a), to = row(step.to)
            for index in 0..<Self.width { to[index] = Double(T(truncatingIfNeeded: a[index])).bitPattern }
        case .same: ask(step, T.self) { $0 == $1 }
        case .other: ask(step, T.self) { $0 != $1 }
        case .less: ask(step, T.self) { $0 < $1 }
        case .atMost: ask(step, T.self) { $0 <= $1 }
        // The reader makes these for decimals, and those of answers are done above.
        case .floor, .round, .root, .both, .either, .turned: lost = .max
        }
    }

    // MARK: Decimals

    /// What is reckoned must be a number that is not infinite; what is only chosen or cut may be.
    @inline(__always)
    private mutating func each(_ step: ScanFormula.Step, isReckoned: Bool = true, _ body: (Double, Double) -> Double) {
        let a = row(step.a), b = row(step.b), to = row(step.to)
        for index in 0..<Self.width {
            let result = body(Double(bitPattern: a[index]), Double(bitPattern: b[index]))
            to[index] = result.bitPattern
            marks[index] = result.isFinite ? 0 : 1
        }
        if isReckoned { lost |= marked }
    }

    @inline(__always)
    private func ask(_ step: ScanFormula.Step, _ body: (Double, Double) -> Bool) {
        let a = row(step.a), b = row(step.b)
        for index in 0..<Self.width { marks[index] = body(Double(bitPattern: a[index]), Double(bitPattern: b[index])) ? 1 : 0 }
        answers[step.to] = marked
    }

    private mutating func decimal(_ step: ScanFormula.Step) {
        switch step.act {
        case .add: each(step) { $0 + $1 }
        case .subtract: each(step) { $0 - $1 }
        case .multiply: each(step) { $0 * $1 }
        case .divide: each(step) { $0 / $1 }
        case .remainder: each(step) { $0.truncatingRemainder(dividingBy: $1) }
        case .root: each(step) { a, _ in a.squareRoot() }
        case .negate: each(step, isReckoned: false) { a, _ in -a }
        case .size: each(step, isReckoned: false) { a, _ in abs(a) }
        case .lower: each(step, isReckoned: false) { $1 < $0 ? $1 : $0 }
        case .higher: each(step, isReckoned: false) { $1 > $0 ? $1 : $0 }
        case .floor: each(step, isReckoned: false) { a, _ in a.rounded(.down) }
        case .round: each(step, isReckoned: false) { a, _ in a.rounded(.toNearestOrAwayFromZero) }
        case .same: ask(step) { $0 == $1 }
        case .other: ask(step) { $0 != $1 }
        case .less: ask(step) { $0 < $1 }
        case .atMost: ask(step) { $0 <= $1 }
        // The reader refuses these for decimals, and those of answers are done above.
        case .bitAnd, .bitOr, .bitXor, .shiftUp, .shiftDown, .widen, .both, .either, .turned: lost = .max
        }
    }
}
