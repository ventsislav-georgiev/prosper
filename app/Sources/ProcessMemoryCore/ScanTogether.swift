import Foundation

/// Why several values cannot be looked for.
public struct TogetherFault: Error, Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case empty
        /// The line is longer than `ScanTogether.longestLine` bytes.
        case tooLong(limit: Int)
        case tooManyValues(limit: Int)
        case unknownWord
        /// A word that may stand once stands twice.
        case twice
        /// A quote that does not end.
        case unfinished
        /// Not two numbers with a minus between them.
        case notRange
        case number(TypedValueRefusal)
        case pattern(PatternRefusal)
        /// A text over more than one line cannot stand in a line.
        case newLine
        /// "The same again" of no number of this type before it.
        case nothingBefore
        /// With room between the values only one of them may come again.
        case severalAgain
        case badGap(limit: Int)
        /// In any order nothing can be left out: say how wide the stretch is.
        case gapInAnyOrder
        case needsStretch
        case stretchTooShort(needs: Int)
        case stretchTooLong(limit: Int)
        case badStep(limit: Int)
        /// It would be found everywhere.
        case onlyAnything
    }
    public let reason: Reason
    /// The word of the line, or the value; the first is 1. Nil: all of it.
    public let at: Int?

    init(_ reason: Reason, at: Int? = nil) { (self.reason, self.at) = (reason, at) }
}

/// #3435: several values that stand together: all within `stretch` bytes, none over another, the first of them at the
/// place of the hit, which is a multiple of `step`.
public struct ScanTogether: Equatable, Sendable {
    public static let mostValues = 16
    /// Each more doubles the ways to look for.
    public static let mostInAnyOrder = 8
    public static let mostStretch = 1024
    /// With a value that comes again somewhere: then each place is looked at for each value it may have.
    public static let mostStretchOfSame = 256
    public static let mostStep = 4096
    public static let longestLine = 1024

    public enum Order: Equatable, Sendable, CaseIterable {
        /// One behind the other as typed. When the stretch is longer than the values there may be room between them, and
        /// each is taken at the first place where it fits.
        case given
        /// Numbers only at multiples of their size.
        case fitting
        case any
    }

    /// The numbers a value can be. A whole number is found with a sign or without.
    public enum Kind: String, CaseIterable, Sendable {
        case whole1 = "1", whole2 = "2", whole4 = "4", whole8 = "8", float = "F", double = "D"

        public var size: Int {
            switch self {
            case .whole1: 1
            case .whole2: 2
            case .whole4, .float: 4
            case .whole8, .double: 8
            }
        }

        fileprivate var signed: ValueType {
            switch self {
            case .whole1: .int8
            case .whole2: .int16
            case .whole4: .int32
            case .whole8: .int64
            case .float: .float
            case .double: .double
            }
        }

        fileprivate var unsigned: ValueType {
            switch self {
            case .whole1: .uint8
            case .whole2: .uint16
            case .whole4: .uint32
            case .whole8: .uint64
            case .float: .float
            case .double: .double
            }
        }
    }

    /// Numbers as typed, with a point. A decimal is found within one unit of its last digit, both ends included.
    public enum What: Equatable, Sendable {
        case number(Kind, String)
        /// Both ends included.
        case range(Kind, String, String)
        case any(Kind)
        /// The same bytes as an earlier value has, counted from 0 with the gaps.
        case same(Kind, as: Int)
        case text(String, TextForm, ignoresCase: Bool)
        /// As `ScanRule(searchBytes:)` reads them.
        case bytes(String)
        /// So many bytes that do not matter.
        case gap(Int)
    }

    public struct Value: Equatable, Sendable {
        public let what: What
        /// Marked by the person: this one is wanted for the list, the others only help to find it.
        public let isPicked: Bool

        public init(_ what: What, isPicked: Bool = false) { (self.what, self.isPicked) = (what, isPicked) }
    }

    /// One value, ready to compare.
    enum Test: Equatable, Sendable {
        /// From `low` on, `span` numbers more, counted round the end of the type: so one test does for both signs.
        case whole(low: UInt64, span: UInt64)
        /// `low` belongs to it, `high` does not.
        case float(low: Double, high: Double)
        case double(low: Double, high: Double)
        case pattern(ScanPattern)
        case gap
    }

    struct Part: Equatable, Sendable {
        let test: Test
        let size: Int
        let isNumber: Bool
        /// The value this one has to be the same as.
        let root: Int?
        var isGap: Bool { test == .gap }
    }

    /// Numbers and bytes in the one way the line writes them.
    public let values: [Value]
    public let order: Order
    public let stretch: Int
    public let step: Int
    let parts: [Part]
    /// Bytes of the values themselves, gaps apart.
    let width: Int
    /// The value that comes again, where it has to be looked for: with room between the values, or in any order.
    let again: Int?

    /// `stretch` nil: as many bytes as the values have, one right behind the other.
    public init(_ values: [Value], order: Order = .given, stretch: Int? = nil, step: Int = 4) throws(TogetherFault) {
        if values.isEmpty { throw TogetherFault(.empty) }
        let most = order == .given ? Self.mostValues : Self.mostInAnyOrder
        if values.count > most { throw TogetherFault(.tooManyValues(limit: most)) }
        guard (1...Self.mostStep).contains(step) else { throw TogetherFault(.badStep(limit: Self.mostStep)) }
        var parts: [Part] = [], written: [Value] = [], roots: Set<Int> = []
        for (index, value) in values.enumerated() {
            let what: What, part: Part
            do throws(TogetherFault.Failure) { (what, part) = try Self.read(value.what, parts, written) } catch {
                throw TogetherFault(error.reason, at: index + 1)
            }
            if part.isGap, order != .given { throw TogetherFault(.gapInAnyOrder, at: index + 1) }
            if let root = part.root { roots.insert(root) }
            parts.append(part)
            written.append(Value(what, isPicked: value.isPicked))
        }
        // At most 16 values of at most 1,024 bytes.
        let sum = parts.reduce(0) { $0 + $1.size }
        guard let stretch = stretch ?? (order == .given ? sum : nil) else { throw TogetherFault(.needsStretch) }
        if stretch < sum { throw TogetherFault(.stretchTooShort(needs: sum)) }
        if stretch > Self.mostStretch { throw TogetherFault(.stretchTooLong(limit: Self.mostStretch)) }
        let isLoose = order != .given || stretch > sum
        if isLoose, let root = roots.first {
            if roots.count > 1 { throw TogetherFault(.severalAgain) }
            if stretch > Self.mostStretchOfSame { throw TogetherFault(.stretchTooLong(limit: Self.mostStretchOfSame)) }
            again = root
        } else { again = nil }
        guard zip(parts, written).contains(where: { part, value in
            if case .any = value.what { return false }
            return !part.isGap
        }) else { throw TogetherFault(.onlyAnything) }
        (self.values, self.order, self.stretch, self.step, self.parts) = (written, order, stretch, step, parts)
        width = parts.reduce(0) { $1.isGap ? $0 : $0 + $1.size }
        if line.utf8.count > Self.longestLine { throw TogetherFault(.tooLong(limit: Self.longestLine)) }
    }

    // MARK: Reading one value

    private static let locale = Locale(identifier: "en_US_POSIX")

    private static func read(_ what: What, _ before: [Part], _ values: [Value]) throws(TogetherFault.Failure) -> (What, Part) {
        func part(_ kind: Kind, _ test: Test, root: Int? = nil) -> Part { Part(test: test, size: kind.size, isNumber: true, root: root) }
        switch what {
        case .number(let kind, let text):
            let one = try number(text, kind)
            return (.number(kind, one.text), part(kind, one.test(to: nil, kind)))
        case .range(let kind, let first, let second):
            var one = try number(first, kind), two = try number(second, kind)
            if kind.signed.isDecimal ? one.value > two.value : one.whole > two.whole { swap(&one, &two) }
            // Below zero only a number with a sign, and then the other end has to be one too.
            if let limits = kind.signed.wholeLimits, one.whole < 0, two.whole > limits.upperBound { throw .init(.number(.tooLarge)) }
            return (.range(kind, one.text, two.text), part(kind, one.test(to: two, kind)))
        case .any(let kind): return (what, part(kind, .whole(low: 0, span: mask(kind.size))))
        case .same(let kind, let other):
            guard values.indices.contains(other), before[other].isNumber, Self.kind(values[other].what) == kind else {
                throw .init(.nothingBefore)
            }
            let root = before[other].root ?? other
            return (what, part(kind, before[root].test, root: root))
        case .text(let text, let form, let ignoresCase):
            if text.unicodeScalars.contains(where: CharacterSet.newlines.contains) { throw .init(.newLine) }
            do throws(PatternRefusal) {
                let pattern = try ScanPattern.text(text, form, ignoresCase: ignoresCase)
                return (what, Part(test: .pattern(pattern), size: pattern.count, isNumber: false, root: nil))
            } catch { throw .init(.pattern(error)) }
        case .bytes(let text):
            do throws(PatternRefusal) {
                let pattern = try ScanPattern.bytes(text)
                return (.bytes(pattern.hex), Part(test: .pattern(pattern), size: pattern.count, isNumber: false, root: nil))
            } catch { throw .init(.pattern(error)) }
        case .gap(let count):
            guard (1...mostStretch).contains(count) else { throw .init(.badGap(limit: mostStretch)) }
            return (what, Part(test: .gap, size: count, isNumber: false, root: nil))
        }
    }

    private static func kind(_ what: What) -> Kind? {
        switch what {
        case .number(let kind, _), .range(let kind, _, _), .any(let kind), .same(let kind, _): kind
        case .text, .bytes, .gap: nil
        }
    }

    static func mask(_ size: Int) -> UInt64 { size >= 8 ? .max : 1 << UInt64(8 * size) - 1 }

    /// A typed number: how the line writes it, and what it finds.
    private struct Typed {
        let text: String
        /// 0 for a decimal.
        let whole: Int128
        /// Its nearest double, only to put two in order.
        let value: Double
        let finds: TypedValue.Finds?

        func test(to end: Typed?, _ kind: Kind) -> Test {
            guard let finds else {
                // Not below `whole`, and both fit one type.
                let span = end.map { UInt64(truncatingIfNeeded: $0.whole - whole) } ?? 0
                return .whole(low: UInt64(truncatingIfNeeded: whole) & mask(kind.size), span: span)
            }
            var (low, high) = (finds.low, finds.high)
            if let end { (low, high) = (value, kind == .float ? Double(Float(end.value).nextUp) : end.value.nextUp) }
            return kind == .float ? .float(low: low, high: high) : .double(low: low, high: high)
        }
    }

    static func isNumber(_ text: String, _ kind: Kind) -> Bool { (try? number(text, kind)) != nil }

    private static func number(_ text: String, _ kind: Kind) throws(TogetherFault.Failure) -> Typed {
        func read(_ text: String, _ type: ValueType) throws(TypedValueRefusal) -> TypedValue {
            try TypedValue(text, as: type, rounding: type.isDecimal ? .near : .rounded, locale: locale)
        }
        do throws(TypedValueRefusal) {
            guard kind == .float || kind == .double else {
                let typed: TypedValue
                do throws(TypedValueRefusal) { typed = try read(text, kind.signed) } catch {
                    guard error == .tooLarge else { throw error }
                    typed = try read(text, kind.unsigned)
                }
                guard case .whole(let whole) = typed.number else { throw .notANumber }
                return Typed(text: "\(whole)", whole: whole, value: Double(whole), finds: nil)
            }
            let amount = try Amount(text, locale: locale)
            // "1e3" is not "1000": it has one digit that counts.
            let written = amount.exponent > 0 ? amount.scientific : amount.plain
            guard case .decimal(let value, let finds) = try read(written, kind.signed).number else { throw .notANumber }
            return Typed(text: written, whole: 0, value: value, finds: finds)
        } catch { throw TogetherFault.Failure(.number(error)) }
    }
}

extension TogetherFault {
    /// Of one value, before its number is known.
    struct Failure: Error {
        let reason: Reason
        init(_ reason: Reason) { self.reason = reason }
    }
}
