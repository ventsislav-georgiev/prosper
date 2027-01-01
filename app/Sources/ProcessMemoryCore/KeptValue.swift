import Foundation

/// #3159: why one row did not take a value. Never carries the value, the name or the address.
public enum KeptMiss: Error, Equatable, Sendable {
    /// The typed text is no value of the row's kind.
    case typed(TypedValueRefusal)
    case dividedByZero
    /// A whole number that leaves a rest. Never cut without a word.
    case leavesRest
    /// Arithmetic on not-a-number or an infinity.
    case noNumberThere
    /// Arithmetic needs the row's own value, and none was read yet.
    case notRead
    case cannotBeRead
    case group
    /// The row has no address now.
    case nowhere(PlaceFault)
    /// The row stands at another address than the one that was written.
    case moved
    /// #3488: directly before the write the pointers led to another address than the one that was shown.
    case leadsElsewhere
    /// A chosen row above covers one of the same bytes: they are written once.
    case sameBytes
    /// The typed text or bytes are more than the row has.
    case longerThanRow
    /// The typed text has U+FFFD, which stands for bytes that are no text.
    case brokenText
    /// The typed bytes are none: at this character, 1 for the first. The character itself is not said.
    case notHex(at: Int)
    case halfByte(at: Int)
    /// #3457: neither 0 nor 1, also not said which.
    case notBit(at: Int)
    /// Fewer or more bits than the row has: so many.
    case bitCount(Int)
    /// The caller's answers after a write.
    case refused
    case otherValueThere
    case noAnswer
    /// #3434: what the memory tool says.
    case nothingThere, readOnly, stopped
    /// Written, and then something else lay there.
    case notConfirmed
    /// #3450: a raise or a lowering that stops there has nothing left to do.
    case atLimit
    /// #3535: a value from before, and another library lies there now than when it was written, or none, or one where none was.
    case otherLibrary
    /// That cannot be told, and other bytes lie there than were written.
    case libraryUnknown
    /// #3625: a script held it, and could not go on at the address where it stands now.
    case notWrittenThere
    /// #3568: what a type of one's own says; never its `.value`, see `OwnTypeMiss.kept`.
    indirect case ownType(OwnTypeMiss)
}

/// The bytes of one value (lowest byte first, as in the memory of a Mac) as text, and typed text as bytes.
///
/// What `text` gives can be typed back and gives the same bytes. So there are no marks between thousands, and:
/// - minus zero is "-0";
/// - the infinities are "infinity" and "-infinity" ("inf" can be typed too);
/// - not-a-number is "NaN"; one with other bits than the usual ones is "NaN 0x7F800001";
/// - a hex row shows the bits of the value in full width, for decimals and numbers below zero too. There a text that
///   begins with 0x is read as bits; any other text is a number as in a plain row.
public enum KeptValue {
    enum Number: Equatable {
        case whole(Int128)
        case decimal(Double)
    }

    /// Nil when the bytes are not exactly as many as the kind has.
    public static func text(_ bytes: [UInt8], kind: ValueType, hex: Bool, locale: Locale) -> String? {
        guard let bits = Self.bits(bytes, kind) else { return nil }
        if hex { return hexText(bits, kind) }
        switch kind {
        case .float: return decimalText(Float(bitPattern: UInt32(truncatingIfNeeded: bits)), bits, kind, locale)
        case .double: return decimalText(Double(bitPattern: bits), bits, kind, locale)
        default: return "\(whole(bits, kind))"
        }
    }

    /// Exactly as many bytes as the kind has.
    public static func bytes(_ text: String, kind: ValueType, hex: Bool, locale: Locale) throws(KeptMiss) -> [UInt8] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex, trimmed.lowercased().hasPrefix("0x") {
            return bytes(ofBits: try bits(typed: trimmed, kind), kind)
        }
        if kind.isDecimal, let special = try Self.special(trimmed, kind, locale) { return special }
        return bytes(of: try number(trimmed, kind, locale), kind)
    }

    /// Whether a number calculates with this instead of taking it as its new value.
    package static func isStep(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).first.map("+*/".contains) == true }

    /// What a typed change makes of a row's own value `own`. "+5", "*2" and "/2" at the start calculate; everything
    /// else is the new value, "-5" too, since the list shows minus five that way. "+-5" takes five away.
    /// `stops` (#3450): "+" ends at the limit of the kind instead of being refused; it never goes around it.
    public static func change(_ text: String, own: [UInt8]?, kind: ValueType, hex: Bool,
                              locale: Locale, stops: Bool = false) throws(KeptMiss) -> [UInt8] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isStep(trimmed), let sign = trimmed.first else {
            return try bytes(trimmed, kind: kind, hex: hex, locale: locale)
        }
        let rest = String(trimmed.dropFirst())
        guard !rest.allSatisfy(\.isWhitespace) else { throw .typed(.unfinished) }
        guard let own else { throw .notRead }
        guard let mine = number(own, kind) else { throw .cannotBeRead }
        switch mine {
        case .whole(let value): return bytes(of: .whole(try whole(value, sign, rest, kind, locale, stops)), kind)
        case .decimal(let value): return bytes(of: .decimal(try decimal(value, sign, rest, kind, locale, stops)), kind)
        }
    }

    static func number(_ bytes: [UInt8], _ kind: ValueType) -> Number? {
        guard let bits = Self.bits(bytes, kind) else { return nil }
        switch kind {
        case .float: return .decimal(Double(Float(bitPattern: UInt32(truncatingIfNeeded: bits))))
        case .double: return .decimal(Double(bitPattern: bits))
        default: return .whole(whole(bits, kind))
        }
    }

    // MARK: Arithmetic

    private static func whole(_ own: Int128, _ sign: Character, _ rest: String, _ kind: ValueType,
                              _ locale: Locale, _ stops: Bool) throws(KeptMiss) -> Int128 {
        // The other number may lie outside the row's own kind: "+-1" for one without a sign.
        let other: Int128
        do throws(KeptMiss) {
            other = try wholeOperand(rest, .uint64, locale)
        } catch {
            guard error == .typed(.negative) else { throw error }
            other = try wholeOperand(rest, .int64, locale)
        }
        let result: (partialValue: Int128, overflow: Bool)
        switch sign {
        case "*": result = own.multipliedReportingOverflow(by: other)
        case "/":
            guard other != 0 else { throw .dividedByZero }
            guard own % other == 0 else { throw .leavesRest }
            result = own.dividedReportingOverflow(by: other)
        default: result = own.addingReportingOverflow(other)
        }
        guard !result.overflow, let limits = kind.wholeLimits, limits.contains(result.partialValue) else {
            if stops, sign == "+", let limits = kind.wholeLimits {
                let end = other > 0 ? limits.upperBound : limits.lowerBound
                guard own != end else { throw .atLimit }
                return end
            }
            throw .typed(.tooLarge)
        }
        return result.partialValue
    }

    private static func wholeOperand(_ text: String, _ kind: ValueType, _ locale: Locale) throws(KeptMiss) -> Int128 {
        guard case .whole(let value) = try number(text, kind, locale) else { throw .typed(.notANumber) }
        return value
    }

    private static func decimal(_ own: Double, _ sign: Character, _ rest: String, _ kind: ValueType,
                                _ locale: Locale, _ stops: Bool) throws(KeptMiss) -> Double {
        guard case .decimal(let other) = try number(rest, .double, locale) else { throw .typed(.notANumber) }
        guard own.isFinite else { throw .noNumberThere }
        let exact: Double
        switch sign {
        case "*": exact = own * other
        case "/":
            guard other != 0 else { throw .dividedByZero }
            exact = own / other
        default: exact = own + other
        }
        let result = kind == .float ? Double(Float(exact)) : exact
        if stops, sign == "+", other.isFinite, !result.isFinite {
            let most = kind == .float ? Double(Float.greatestFiniteMagnitude) : .greatestFiniteMagnitude, end = other > 0 ? most : -most
            guard own != end else { throw .atLimit }
            return end
        }
        guard result.isFinite else { throw .typed(.tooLarge) }
        let isProduct = sign != "+"
        if result == 0, exact != 0 || (isProduct && own != 0 && other != 0) { throw .typed(.tooSmall) }
        return result
    }

    // MARK: Text to number

    private static func number(_ text: String, _ kind: ValueType, _ locale: Locale) throws(KeptMiss) -> Number {
        do throws(TypedValueRefusal) {
            switch try TypedValue(text, as: kind, locale: locale).number {
            case .whole(let value): return .whole(value)
            case .decimal(let value, _): return .decimal(value)
            }
        } catch {
            throw .typed(error)
        }
    }

    private static func bits(typed text: String, _ kind: ValueType) throws(KeptMiss) -> UInt64 {
        let pattern: ValueType = switch kind.size {
        case 1: .uint8
        case 2: .uint16
        case 4: .uint32
        default: .uint64
        }
        guard case .whole(let value) = try number(text, pattern, Locale(identifier: "en_US_POSIX")) else {
            throw .typed(.notANumber)
        }
        return UInt64(truncatingIfNeeded: value)
    }

    /// The decimals `TypedValue` has no text for: minus zero, the infinities and not-a-number. Nil for all others.
    private static func special(_ text: String, _ kind: ValueType, _ locale: Locale) throws(KeptMiss) -> [UInt8]? {
        let isMinus = text.first == "-" || text.first == "\u{2212}"
        let word = (isMinus ? String(text.dropFirst()) : text).lowercased()
        switch word {
        case "infinity", "inf": return bytes(of: .decimal(isMinus ? -.infinity : .infinity), kind)
        case "nan" where !isMinus: return bytes(of: .decimal(.nan), kind)
        default: break
        }
        if !isMinus, word.hasPrefix("nan 0x") {
            let made = bytes(ofBits: try bits(typed: String(word.dropFirst(4)), kind), kind)
            guard case .decimal(let value)? = number(made, kind), value.isNaN else { throw .typed(.notANumber) }
            return made
        }
        let digits = word.trimmingCharacters(in: .whitespaces)
        let marks = "." + (locale.decimalSeparator ?? "")
        guard isMinus, digits.contains("0"), digits.allSatisfy({ $0 == "0" || marks.contains($0) }) else { return nil }
        guard case .decimal(0) = try number(digits, kind, locale) else { return nil }
        return bytes(of: .decimal(-0.0), kind)
    }

    // MARK: Bits

    private static func bits(_ bytes: [UInt8], _ kind: ValueType) -> UInt64? {
        guard bytes.count == kind.size else { return nil }
        return bytes.reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }

    private static func bytes(ofBits bits: UInt64, _ kind: ValueType) -> [UInt8] {
        (0..<kind.size).map { UInt8(truncatingIfNeeded: bits >> (8 * UInt64($0))) }
    }

    static func bytes(of number: Number, _ kind: ValueType) -> [UInt8] {
        switch number {
        case .whole(let value): bytes(ofBits: UInt64(truncatingIfNeeded: value), kind)
        case .decimal(let value) where kind == .float: bytes(ofBits: UInt64(Float(value).bitPattern), kind)
        case .decimal(let value): bytes(ofBits: value.bitPattern, kind)
        }
    }

    private static func whole(_ bits: UInt64, _ kind: ValueType) -> Int128 {
        switch kind {
        case .int8: Int128(Int8(truncatingIfNeeded: bits))
        case .int16: Int128(Int16(truncatingIfNeeded: bits))
        case .int32: Int128(Int32(truncatingIfNeeded: bits))
        case .int64: Int128(Int64(truncatingIfNeeded: bits))
        default: Int128(bits)
        }
    }

    private static func hexText(_ bits: UInt64, _ kind: ValueType) -> String {
        let digits = String(bits, radix: 16, uppercase: true)
        return "0x" + String(repeating: "0", count: max(0, kind.size * 2 - digits.count)) + digits
    }

    /// The shortest text that is this number and no other, with the locale's decimal mark.
    private static func decimalText<T: BinaryFloatingPoint & LosslessStringConvertible>(
        _ value: T, _ bits: UInt64, _ kind: ValueType, _ locale: Locale
    ) -> String {
        if value.isNaN {
            return bytes(ofBits: bits, kind) == bytes(of: .decimal(.nan), kind) ? "NaN" : "NaN " + hexText(bits, kind)
        }
        if value.isInfinite { return value < 0 ? "-infinity" : "infinity" }
        var text = value.description
        if text.hasSuffix(".0") { text.removeLast(2) }
        return text.replacingOccurrences(of: ".", with: locale.decimalSeparator ?? ".")
    }
}
