import Foundation

/// Why a search by a type of one's own cannot be made.
public enum OwnTypeSearchFault: Error, Equatable, Sendable {
    /// A typed number is none of the shown ones.
    case typed(RuleRefusal)
    /// No number in memory is shown so: there is nothing to look for.
    case neverShown
    /// The search reads the bytes of a decimal in the order of this Mac only, and a formula cannot turn them.
    case turnedDecimal
    /// "Up by", "down by" and percent, which need a rounding of the shown number that no formula has.
    case notForOwnTypes
    /// With the typed numbers in it, the formula goes over a limit of `ScanFormula`.
    case tooLong
}

/// #3539: a search for shown values, as one that the search knows already: nothing in it says that there is a type of one's own.
///
///     the formula                            whole number               its bytes turned
///     goes only up or only down              range of the number        formula; one number alone: that one
///     anything else                          formula                    formula
///
/// A decimal goes the same ways, but turned it cannot be searched by its size. "Same", "changed" and the search for everything look at the
/// bits alone and always work. "Up" and "down" are formulas.
public struct OwnTypeSearch: Equatable, Sendable, PointerMapPrivate {
    public let rule: ScanRule
    /// What is typed for that rule, in `OwnTypeSearch.locale`.
    public let first: String
    public let second: String

    public static let locale = Locale(identifier: "en_US_POSIX")
}

/// An end of what is searched, as a shown number.
private struct ShownEnd {
    let number: KeptValue.Number
    let isIn: Bool

    /// Whether `other` lies on the right side of this lower end, or of this upper one.
    func takes(_ other: KeptValue.Number, isLower: Bool) -> Bool {
        switch (number, other) {
        case (.whole(let end), .whole(let other)): isIn && end == other || (isLower ? other > end : other < end)
        case (.decimal(let end), .decimal(let other)): isIn && end == other || (isLower ? other > end : other < end)
        default: false
        }
    }
}

/// From `low` to `high`, no end being no limit; or all that lies outside.
private struct ShownSpan {
    var low: ShownEnd?
    var high: ShownEnd?
    var isOutside = false
}

public extension OwnType {
    /// `isNot` and `rounding` as in `ScanRule`. What has no answer in the formula, or is infinite, is never looked for, with "not" neither.
    func search(_ kind: RuleKind, _ text: String = "", _ secondText: String = "", isNot: Bool = false, rounding: DecimalRounding = .rounded,
                locale: Locale) throws(OwnTypeSearchFault) -> OwnTypeSearch {
        switch kind {
        case .unknown, .same, .changed:
            guard !isNot else { throw .notForOwnTypes }
            return try plain(kind)
        case .up, .down:
            let sign = kind == .up ? (isNot ? "<=" : ">") : (isNot ? ">=" : "<")
            return try asked("(\(searched)) \(sign) (\(searched.replacingOccurrences(of: "value", with: "before")))")
        case .upBy, .downBy, .formula: throw .notForOwnTypes
        case .exact, .more, .less, .between: break
        }
        guard !isTurnedForReal || !type.isDecimal else { throw .turnedDecimal }
        let span = try self.span(kind, text, secondText, isNot, rounding, locale)
        if let range = range(span) {
            if span.isOutside {
                if !type.isDecimal, !isTurnedForReal, hasAnswersEverywhere {
                    // None is shown so: all are others.
                    return try range.isEmpty ? plain(.between, places.lowerBound..<places.upperBound + 1) : plain(.between, range, isNot: true)
                }
            } else {
                guard !range.isEmpty else { throw .neverShown }
                // Not by `count`, which is an Int: a range of 8 bytes has more numbers.
                if range.upperBound - range.lowerBound == 1, !type.isDecimal { return try plain(.exact, range) }
                if !isTurnedForReal { return try plain(.between, range) }
            }
        }
        return try asked(condition(span))
    }
}

private extension OwnType {
    /// One byte has no order.
    var isTurnedForReal: Bool { isTurned && type.size > 1 }

    // MARK: What is searched

    func span(_ kind: RuleKind, _ text: String, _ secondText: String, _ isNot: Bool, _ rounding: DecimalRounding,
              _ locale: Locale) throws(OwnTypeSearchFault) -> ShownSpan {
        func typed(_ text: String, _ field: RuleRefusal.Field) throws(OwnTypeSearchFault) -> TypedValue.Number {
            do { return try TypedValue(text, as: shown, rounding: rounding, locale: locale).number } catch {
                throw .typed(RuleRefusal(field: field, reason: error))
            }
        }
        func number(_ value: TypedValue.Number) -> KeptValue.Number {
            switch value {
            case .whole(let value): .whole(value)
            case .decimal(let value, _): .decimal(value)
            }
        }
        let first = try typed(text, .first)
        switch kind {
        case .more: return isNot ? ShownSpan(high: ShownEnd(number: number(first), isIn: true)) : ShownSpan(low: ShownEnd(number: number(first), isIn: false))
        case .less: return isNot ? ShownSpan(low: ShownEnd(number: number(first), isIn: true)) : ShownSpan(high: ShownEnd(number: number(first), isIn: false))
        case .between:
            let a = ShownEnd(number: number(first), isIn: true), b = ShownEnd(number: number(try typed(secondText, .second)), isIn: true)
            return a.takes(b.number, isLower: true) ? ShownSpan(low: a, high: b, isOutside: isNot) : ShownSpan(low: b, high: a, isOutside: isNot)
        default:
            if case .decimal(_, let finds) = first {
                return ShownSpan(low: ShownEnd(number: .decimal(finds.low), isIn: true), high: ShownEnd(number: .decimal(finds.high), isIn: false), isOutside: isNot)
            }
            let end = ShownEnd(number: number(first), isIn: true)
            return ShownSpan(low: end, high: end, isOutside: isNot)
        }
    }

    // MARK: By the range of the number

    /// The numbers of the type in their order, decimals by their bits: each has its place, and the next one the next.
    var places: ClosedRange<Int128> {
        switch type {
        case .float:
            let most = Int128(Float.greatestFiniteMagnitude.bitPattern)
            return -most...most
        case .double:
            let most = Int128(Double.greatestFiniteMagnitude.bitPattern)
            return -most...most
        default: return type.wholeLimits ?? 0...0
        }
    }

    func number(at place: Int128) -> KeptValue.Number {
        switch type {
        case .float:
            let size = Double(Float(bitPattern: UInt32(truncatingIfNeeded: place.magnitude)))
            return .decimal(place < 0 ? -size : size)
        case .double:
            let size = Double(bitPattern: UInt64(truncatingIfNeeded: place.magnitude))
            return .decimal(place < 0 ? -size : size)
        default: return .whole(place)
        }
    }

    func place(of number: KeptValue.Number) -> Int128 {
        switch number {
        case .whole(let value): value
        case .decimal(let value):
            type == .float ? Int128(Float(value.magnitude).bitPattern) * (value < 0 ? -1 : 1) : Int128(value.magnitude.bitPattern) * (value < 0 ? -1 : 1)
        }
    }

    /// The shown number at a place; nil where there is none.
    func seen(at place: Int128) -> KeptValue.Number? {
        guard let bytes = try? seen(turned(KeptValue.bytes(of: number(at: place), type))) else { return nil }
        return KeptValue.number(bytes, shown)
    }

    var hasAnswersEverywhere: Bool { seen(at: places.lowerBound) != nil && seen(at: places.upperBound) != nil }

    /// The places whose shown number lies between the ends, looked for by halves: about 130 times the formula at most. Nil when it goes
    /// both up and down, or no place with an answer was found to start from. The places with an answer lie side by side then, since each
    /// step goes one way only, so what has none lies on the side of that place where it is.
    func range(_ span: ShownSpan) -> Range<Int128>? {
        guard let links, let rises = OwnTypeLink.rises(links) else { return nil }
        let places = places, ends = [span.low, span.high].compactMap { $0?.number }
        let near = ends.compactMap { end in
            (try? memory(KeptValue.bytes(of: end, shown))).flatMap { KeptValue.number(turned($0), type) }.map(place)
        }
        guard let known = (near + [0, 1, -1, places.lowerBound, places.upperBound]).first(where: { places.contains($0) && seen(at: $0) != nil }) else { return nil }
        /// The first place from which on `isPast` holds; one behind the last when nowhere.
        func first(_ isPast: (Int128) -> Bool) -> Int128 {
            var low = places.lowerBound, high = places.upperBound + 1
            while low < high {
                let middle = low + (high - low) / 2
                if isPast(middle) { high = middle } else { low = middle + 1 }
            }
            return low
        }
        func takes(_ end: ShownEnd?, _ number: KeptValue.Number, isLower: Bool) -> Bool { end?.takes(number, isLower: isLower) ?? true }
        let start = first { at in seen(at: at).map { takes(rises ? span.low : span.high, $0, isLower: rises) } ?? (at > known) }
        let end = first { at in seen(at: at).map { !takes(rises ? span.high : span.low, $0, isLower: !rises) } ?? (at > known) }
        return start..<max(start, end)
    }

    // MARK: As a request

    func plain(_ kind: RuleKind, _ range: Range<Int128> = 0..<0, isNot: Bool = false) throws(OwnTypeSearchFault) -> OwnTypeSearch {
        /// As the search reads it, in the order of this Mac.
        func text(_ place: Int128) -> String { KeptValue.text(turned(KeptValue.bytes(of: number(at: place), type)), kind: type, hex: false, locale: OwnTypeSearch.locale) ?? "" }
        let first = kind.typedValues > 0 ? text(range.lowerBound) : "", second = kind.typedValues > 1 ? text(range.upperBound - 1) : ""
        do {
            return OwnTypeSearch(rule: try ScanRule(kind, type: type, text: first, secondText: second, isNot: isNot, locale: OwnTypeSearch.locale), first: first, second: second)
        } catch { throw .typed(error) }
    }

    func asked(_ text: String) throws(OwnTypeSearchFault) -> OwnTypeSearch {
        guard !isTurnedForReal || !type.isDecimal else { throw .turnedDecimal }
        // All of it was read before, so only a limit can be in the way.
        do { return OwnTypeSearch(rule: try ScanRule(formula: text, for: .number(type)), first: text, second: "") } catch { throw .tooLong }
    }

    /// The formula, in small letters, over the number that the search reads. No other word has "value" in it.
    var searched: String {
        let formula = formula.lowercased()
        return isTurnedForReal ? formula.replacingOccurrences(of: "value", with: "(\(turnedValue))") : formula
    }

    /// The value with its bytes turned, for whole numbers. The lowest byte becomes the highest and brings the sign, without which a shift
    /// would lose it.
    var turnedValue: String {
        let last = type.size - 1, hasSign = type.wholeLimits.map { $0.lowerBound < 0 } ?? false
        return (0...last).map { at in
            let part = at == 0 ? "bitand(value,255)" : "bitand(shr(value,\(8 * at)),255)"
            let byte = at == 0 && hasSign ? "bitxor(\(part),128)-128" : part
            return at == last ? byte : "shl(\(byte),\(8 * (last - at)))"
        }.joined(separator: "+")
    }

    func condition(_ span: ShownSpan) -> String {
        func literal(_ end: ShownEnd) -> String { OwnTypeLink.literal(end.number, isFloat: type == .float) }
        if let low = span.low, let high = span.high, low.isIn, high.isIn, low.number == high.number {
            return "(\(searched)) \(span.isOutside ? "!=" : "=") \(literal(low))"
        }
        let low = span.low.map { "(\(searched)) \(span.isOutside ? ($0.isIn ? "<" : "<=") : ($0.isIn ? ">=" : ">")) \(literal($0))" }
        let high = span.high.map { "(\(searched)) \(span.isOutside ? ($0.isIn ? ">" : ">=") : ($0.isIn ? "<=" : "<")) \(literal($0))" }
        return [low, high].compactMap { $0 }.joined(separator: span.isOutside ? " or " : " and ")
    }
}
