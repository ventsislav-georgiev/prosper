import Foundation

/// Why a typed text is no value of the chosen type. The texts for people come with the window.
public enum TypedValueRefusal: Error, Equatable, Sendable, CaseIterable {
    case empty
    case notANumber
    /// It stops half way: "-", "0x", "12.", "1e", "5+".
    case unfinished
    /// A decimal mark or an exponent, typed for a whole number. Never cut without a word.
    case notWhole
    /// Below zero, for a type without a sign.
    case negative
    /// Outside the type, at either end.
    case tooLarge
    /// Not zero, but nearer to zero than the type can hold.
    case tooSmall
    /// A decimal with more than 36 digits.
    case tooManyDigits
}

/// #3397: how a program may have come from its number to the digits a person reads. "12.5" finds:
///
///     rounded   12.45 up to, but without, 12.55
///     near      12.4 to 12.6, both ends included: within one unit of the last typed digit
///     cut       12.5 up to, but without, 12.6. Below zero the other way, toward zero: "-12.5" finds -12.5 down to, but
///               without, -12.6. "0" finds all between -1 and 1.
public enum DecimalRounding: UInt8, CaseIterable, Sendable { case rounded = 1, near, cut }

/// A typed text as a number of one type.
public struct TypedValue: Equatable, Sendable {
    /// What "exact" finds for a decimal: `low` belongs to it, `high` does not. Both are numbers of the type. The texts
    /// are the same borders as people write them (with a point), so the window can say "12.45 up to 12.55"; whether they
    /// belong to it themselves says `DecimalRounding`.
    public struct Finds: Equatable, Sendable {
        public let low: Double
        public let high: Double
        public let lowText: String
        public let highText: String
    }

    public enum Number: Equatable, Sendable {
        case whole(Int128)
        /// The nearest number of the type, and what "exact" finds.
        case decimal(Double, finds: Finds)
    }

    public let type: ValueType
    public let number: Number

    /// Reads sign, digits, hex after 0x, one decimal mark (a point always, and the locale's own), an exponent for
    /// decimals, and sums with + and -. Spaces may stand around each part, never inside a number. `rounding` counts for
    /// decimals only.
    public init(_ text: String, as type: ValueType, rounding: DecimalRounding = .rounded,
                locale: Locale = .current) throws(TypedValueRefusal) {
        var reader = TextReader(text, isDecimal: type.isDecimal, mark: locale.decimalSeparator)
        let amount = try reader.sum()
        self.type = type
        if let limits = type.wholeLimits {
            if amount.mantissa < 0, limits.lowerBound == 0 { throw .negative }
            guard limits.contains(amount.mantissa) else { throw .tooLarge }
            number = .whole(amount.mantissa)
        } else if type == .float {
            number = try Self.decimal(amount, as: Float.self, rounding)
        } else {
            number = try Self.decimal(amount, as: Double.self, rounding)
        }
    }

    /// "As many digits as typed": half a unit of the last typed digit to each side, or a whole one. The borders are
    /// worked out in decimal and then rounded to the type once, so 12.45 as a float belongs to "12.5" although it lies a
    /// bit below.
    private static func decimal<T: BinaryFloatingPoint & LosslessStringConvertible>(
        _ amount: Amount, as _: T.Type, _ rounding: DecimalRounding
    ) throws(TypedValueRefusal) -> Number {
        var below = amount, above = amount, hasLow = true, hasHigh = false
        switch rounding {
        case .rounded:
            // At most 36 digits (`Amount.limit`), so ten times that fits.
            below = Amount(mantissa: amount.mantissa * 10 - 5, exponent: amount.exponent - 1)
            above = Amount(mantissa: amount.mantissa * 10 + 5, exponent: amount.exponent - 1)
        case .near:
            below.mantissa -= 1
            above.mantissa += 1
            hasHigh = true
        case .cut:
            // Toward zero, so zero itself has both sides.
            if amount.mantissa <= 0 { (below.mantissa, hasLow) = (amount.mantissa - 1, false) }
            if amount.mantissa >= 0 { above.mantissa += 1 } else { hasHigh = true }
        }
        guard let value = T(amount.scientific), let low = T(below.scientific), let high = T(above.scientific) else {
            throw .notANumber
        }
        guard value.isFinite else { throw .tooLarge }
        if value == 0, amount.mantissa != 0 { throw .tooSmall }
        // More digits than the type holds: the nearest number is still found. Infinity never is.
        let from = max(min(hasLow ? low : low.nextUp, value), -T.greatestFiniteMagnitude)
        let end = hasHigh ? high.nextUp : high
        let to = end > value ? end : value.nextUp
        return .decimal(Double(value), finds: Finds(low: Double(from), high: Double(to),
                                                    lowText: below.plain, highText: above.plain))
    }
}

/// `mantissa` times ten to the `exponent`, exact.
struct Amount {
    /// Below ten to the 36th: room for `* 10 + 5` in 128 bits.
    static let limit: Int128 = 1_000_000_000_000_000_000_000_000_000_000_000_000

    var mantissa: Int128
    var exponent: Int

    var scientific: String { "\(mantissa)e\(exponent)" }

    /// As people write it; with an exponent when that would be a long row of zeros.
    var plain: String {
        if exponent == 0 { return "\(mantissa)" }
        guard (-40...20).contains(exponent) else { return scientific }
        if exponent > 0 { return "\(mantissa)" + String(repeating: "0", count: exponent) }
        let digits = String(mantissa.magnitude)
        let padded = String(repeating: "0", count: max(0, 1 - exponent - digits.count)) + digits
        return "\(mantissa < 0 ? "-" : "")\(padded.dropLast(-exponent)).\(padded.suffix(-exponent))"
    }

    /// The sum, in units of the finer of the two; nil when it needs more than 36 digits.
    func adding(_ other: Amount) -> Amount? {
        let unit = min(exponent, other.exponent)
        guard let a = mantissa(inUnit: unit), let b = other.mantissa(inUnit: unit) else { return nil }
        // Both are below the limit, so the sum fits.
        let sum = a + b
        return sum.magnitude < Self.limit.magnitude ? Amount(mantissa: sum, exponent: unit) : nil
    }

    private func mantissa(inUnit unit: Int) -> Int128? {
        if mantissa == 0 { return 0 }
        var scaled = mantissa
        for _ in 0..<(exponent - unit) {
            // Below the limit, so times ten fits.
            scaled *= 10
            guard scaled.magnitude < Self.limit.magnitude else { return nil }
        }
        return scaled
    }
}

private struct TextReader {
    private let chars: [Character]
    private let isDecimal: Bool
    private let marks: Set<Character>
    private var at = 0

    init(_ text: String, isDecimal: Bool, mark: String?) {
        chars = Array(text)
        self.isDecimal = isDecimal
        marks = Set("." + (mark ?? ""))
    }

    private var next: Character? { at < chars.count ? chars[at] : nil }
    private var tooLong: TypedValueRefusal { isDecimal ? .tooManyDigits : .tooLarge }

    mutating func sum() throws(TypedValueRefusal) -> Amount {
        skipSpaces()
        guard next != nil else { throw .empty }
        var total = try number()
        while true {
            skipSpaces()
            guard next != nil else { return total }
            guard let minus = sign() else { throw .notANumber }
            var part = try number()
            if minus { part.mantissa = -part.mantissa }
            guard let sum = total.adding(part) else { throw tooLong }
            total = sum
        }
    }

    private mutating func number() throws(TypedValueRefusal) -> Amount {
        skipSpaces()
        let minus = sign() ?? false
        skipSpaces()
        var amount = try isHex() ? hex() : decimal()
        if minus { amount.mantissa = -amount.mantissa }
        return amount
    }

    private func isHex() -> Bool {
        next == "0" && at + 1 < chars.count && (chars[at + 1] == "x" || chars[at + 1] == "X")
    }

    private mutating func hex() throws(TypedValueRefusal) -> Amount {
        at += 2
        var amount = Amount(mantissa: 0, exponent: 0)
        guard try digits(base: 16, into: &amount.mantissa) > 0 else { throw stopped }
        return amount
    }

    private mutating func decimal() throws(TypedValueRefusal) -> Amount {
        var amount = Amount(mantissa: 0, exponent: 0)
        let before = try digits(base: 10, into: &amount.mantissa)
        var whole = true
        if let mark = next, marks.contains(mark) {
            at += 1
            whole = false
            let behind = try digits(base: 10, into: &amount.mantissa)
            guard behind > 0 else { throw stopped }
            amount.exponent = -behind
        } else if before == 0 {
            throw stopped
        }
        if next == "e" || next == "E" {
            at += 1
            whole = false
            let minus = sign() ?? false
            var power: Int128 = 0
            guard try digits(base: 10, into: &power) > 0 else { throw stopped }
            // Beyond 9,999 every number is out of every type anyway.
            let capped = Int(min(power, 9_999))
            amount.exponent += minus ? -capped : capped
        }
        guard whole || isDecimal else { throw .notWhole }
        return amount
    }

    /// Reads digits onto `value` and gives their number.
    private mutating func digits(base: Int, into value: inout Int128) throws(TypedValueRefusal) -> Int {
        let start = at
        while let char = next, char.isASCII, let digit = char.hexDigitValue, digit < base {
            // Below the limit before, so times 16 plus 15 fits 128 bits.
            value = value * Int128(base) + Int128(digit)
            guard value < Amount.limit else { throw tooLong }
            at += 1
        }
        return at - start
    }

    /// A digit was needed: the text ends here, or something else stands here.
    private var stopped: TypedValueRefusal { next == nil ? .unfinished : .notANumber }

    /// Reads one sign: true for minus, nil when there is none.
    private mutating func sign() -> Bool? {
        switch next {
        case "+": at += 1; return false
        case "-", "\u{2212}": at += 1; return true
        default: return nil
        }
    }

    private mutating func skipSpaces() {
        while let char = next, char.isWhitespace { at += 1 }
    }
}

extension Amount {
    /// A number that belongs to no type: percent.
    init(_ text: String, locale: Locale) throws(TypedValueRefusal) {
        var reader = TextReader(text, isDecimal: true, mark: locale.decimalSeparator)
        self = try reader.sum()
    }
}
