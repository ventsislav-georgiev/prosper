import Foundation

/// #3484: a rule of one's own, such as `value > 100 and value % 5 = 0` or `abs(value - before) < 0.5`: read once into a flat
/// list of steps, which `FormulaRun` takes for 64 places at a time. The answer is yes or no.
///
/// The words, in small or large letters, from what binds least to what binds most:
///
///     or
///     and
///     not
///     = != < <= > >=      one between two numbers, never in a row
///     + -
///     * / %
///     - before a number
///     value  before  12  1.5  0xFF  ( )
///     abs(a)  floor(a)  round(a)  sqrt(a)  min(a, b)  max(a, b)
///     bitand(a, b)  bitor(a, b)  bitxor(a, b)  shl(a, places)  shr(a, places)
///
/// What the numbers are, by the type that is searched:
///
///     type                 value, before, 12, 0xFF     1.5                            result of a whole and a decimal one
///     int8 to uint32       Int64                       Double                         Double
///     int64                Int64                       Double                         Double
///     uint64               UInt64, never below zero    Double                         Double
///     float, double        Double                      Double (float: its nearest)    all are decimal
///
/// A whole number that meets a decimal one, also in a comparison and in min and max, becomes a Double; past 2 to the 53rd
/// that is the nearest one. Two whole numbers stay whole: 7 / 2 is 3, cut toward zero, and 7 / 2.0 is 3.5. `%` has the sign
/// of its left side. `sqrt` is always decimal; `floor` and `round` (a half goes away from zero) keep the kind they are
/// given. The bit functions take whole numbers only, in 64 bits: a value below zero has ones in front.
///
/// A place where a step has no answer is no hit, whatever the rest says, with `not` and `or` too: a result past the end of
/// Int64, UInt64 or Double (`shl` that loses a bit too, and for uint64 a difference below zero), a division by zero, a
/// shift by less than 0 or more than 63, a root of less than zero, reckoning that gives infinity, and a value, now or
/// before when it is asked for, that is "not a number". Infinity in memory can be compared.
public struct ScanFormula: Equatable, Sendable {
    /// Characters of the text.
    public static let lengthLimit = 1000
    /// Brackets inside each other, those of functions too.
    public static let depthLimit = 32
    /// What is done for each place: signs, functions, comparisons, and a whole number made decimal.
    public static let stepLimit = 200

    /// How the numbers of a step are kept in their 64 bits.
    enum Reckoning: Equatable, Sendable {
        case signed, unsigned, decimal

        /// For the whole numbers of a type; for the values of a decimal one.
        init(_ type: ValueType) {
            switch type {
            case .int8, .uint8, .int16, .uint16, .int32, .uint32, .int64: self = .signed
            case .uint64: self = .unsigned
            case .float, .double: self = .decimal
            }
        }
    }

    enum Act: Equatable, Sendable {
        case add, subtract, multiply, divide, remainder, negate, size, lower, higher, floor, round, root
        case bitAnd, bitOr, bitXor, shiftUp, shiftDown
        /// A whole number as a decimal one.
        case widen
        /// From two numbers to yes or no.
        case same, other, less, atMost
        /// From yes or no to yes or no.
        case both, either, turned
    }

    /// `a`, `b` and `to` are rows of 64 numbers, or of 64 answers for the acts that take or give them. With one operand `b` is `a`.
    struct Step: Equatable, Sendable {
        let act: Act
        let how: Reckoning
        let a: Int, b: Int, to: Int
    }

    struct Gives: Equatable, Sendable {
        let row: Int
        let how: Reckoning
    }

    /// The rows of numbers: the value, the one before, those typed, then results.
    static let valueRow = 0, beforeRow = 1, firstTyped = 2

    public let type: ValueType
    /// Whether it asks for the value of an earlier search.
    public let usesBefore: Bool
    let steps: [Step]
    /// Those typed, as bits.
    let numbers: [UInt64]
    /// All rows of numbers, and those of answers. The last answer is in the first of them.
    let rows: Int, answers: Int
    /// #3539: of a formula that gives a number and no answer: the row it ends in, and how it is kept there.
    let gives: Gives?

    init(type: ValueType, usesBefore: Bool, steps: [Step], numbers: [UInt64], results: Int, answers: Int, gives: Gives? = nil) {
        (self.type, self.usesBefore, self.steps, self.numbers, self.gives) = (type, usesBefore, steps, numbers, gives)
        (rows, self.answers) = (Self.firstTyped + numbers.count + results, answers)
    }
}

/// A mistake in a formula, and where.
public struct FormulaMistake: Error, Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case empty
        case tooLong(limit: Int)
        case tooDeep(limit: Int)
        case tooManySteps(limit: Int)
        /// A sign that is not seen, see `AddressMistake.Reason.hiddenSign`.
        case hiddenSign
        case unknownSign
        case unknownWord
        case valueMissing
        /// Two values with nothing between them.
        case signMissing
        case openBracket
        case strayBracket
        /// Outside of a function; perhaps a decimal mark.
        case strayComma
        /// A function without its bracket.
        case bracketMissing
        /// A function with more or fewer numbers than it takes.
        case takes(Int)
        case notANumber
        case unfinishedNumber
        case tooLarge
        /// Not zero, but nearer to zero than the type can hold.
        case tooSmall
        /// A minus before a whole number of a type that has none below zero.
        case belowZero
        /// `1 < value < 5`.
        case comparedTwice
        /// A number where yes or no belongs: beside "and", or as the whole.
        case notAQuestion
        /// Yes or no where a number belongs.
        case numberNeeded
        case wholeNeeded
        /// It asks neither for `value` nor for `before`, so every place would say the same.
        case asksNothing
        /// `before` in a first search.
        case nothingBefore
        /// Another search than for one type of number.
        case oneTypeOnly
    }

    public let reason: Reason
    /// In UTF-16 units of the text; empty where something is missing.
    public let range: Range<Int>
}
