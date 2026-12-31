import Foundation

/// #3385: percent. The change since the last scan as a share of the old value, always without a sign.
///
///     went up by     now is above old, and the change is at least so many percent of old
///     went down by   now is below old, and the change is at least so many percent of old
///     between        the change, up or down, is from the one to the other, both ends included; 0 % takes no change too
///
/// A negative old value counts by its size: from -100 to -90 is up by 10 %. An old value of 0 has no share, and neither
/// has "not a number" or infinity on either side: such a place fits neither the rule nor its opposite.
///
/// Whole numbers are compared exactly while change and value stay below 2 to the 53rd divided by the typed digits, and
/// to about 15 digits beyond. Decimals get the last digit the type can hold as play, so 0.1 to 0.11 is up by 10 %.
struct ScanShare: Equatable, Sendable {
    /// "Change times `unit` against old value times `amount`": 5.5 % is 55 and 1000, so nothing is rounded.
    struct Part: Equatable, Sendable {
        let amount: Double
        let unit: Double

        init(_ percent: Amount) throws(TypedValueRefusal) {
            if percent.mantissa < 0 { throw .negative }
            guard let value = Double(percent.scientific), value.isFinite else { throw .tooLarge }
            if value == 0, percent.mantissa != 0 { throw .tooSmall }
            if (-20...0).contains(percent.exponent), percent.mantissa < 1 << 53 {
                (amount, unit) = (Double(percent.mantissa), pow(10, Double(2 - percent.exponent)))
            } else {
                (amount, unit) = (value, 100)
            }
        }

        var share: Double { amount / unit }
    }

    let low: Part
    /// Only for "between".
    let high: Part?

    init(_ first: Part, _ second: Part? = nil) {
        guard let second else {
            (low, high) = (first, nil)
            return
        }
        (low, high) = first.share <= second.share ? (first, second) : (second, first)
    }

    /// A percent sign may stand behind the number.
    static func part(_ text: String, locale: Locale) throws(TypedValueRefusal) -> Part {
        var text = text[...]
        while text.last?.isWhitespace == true { text.removeLast() }
        if text.last == "%" { text.removeLast() }
        return try Part(Amount(String(text), locale: locale))
    }

    /// `change` and `old` without a sign; `play` is how far `change` may be off.
    @inline(__always)
    func holds(_ change: Double, of old: Double, play: Double = 0) -> Bool {
        guard (change + play) * low.unit >= low.amount * old else { return false }
        guard let high else { return true }
        return (change - play) * high.unit <= high.amount * old
    }
}
