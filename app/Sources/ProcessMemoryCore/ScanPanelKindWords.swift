import Foundation

/// #3447: the words for all number types at once, for bits and for several values.
extension ScanWords {
    /// In a line of the table: "0 to 500", "any".
    static let rangeWord = "to", anyWord = "any"

    public static func name(_ kind: ScanTableKind) -> String {
        switch kind {
        case .whole1: "1 byte"
        case .whole2: "2 bytes"
        case .whole4: "4 bytes"
        case .whole8: "8 bytes"
        case .float: "Float"
        case .double: "Double"
        case .text: "Text"
        case .textAnyCase: "Text, any case"
        case .wideText: "UTF-16"
        case .wideTextAnyCase: "UTF-16, any case"
        case .bytes: "Bytes"
        case .gap: "Skip bytes"
        }
    }

    /// What a line of this kind takes.
    public static func prompt(_ kind: ScanTableKind) -> String {
        switch kind {
        case .whole1, .whole2, .whole4, .whole8, .float, .double: "5, 0 to 9, any, =1"
        case .text, .textAnyCase, .wideText, .wideTextAnyCase: "text"
        case .bytes: "48 8B ?? 05"
        case .gap: "how many"
        }
    }

    public static func hint(_ kind: ScanTableKind) -> String {
        switch kind {
        case .whole1, .whole2, .whole4, .whole8, .float, .double:
            "A number, two with \u{201C}\(rangeWord)\u{201D} between them, \u{201C}\(anyWord)\u{201D}, or =1 for the same as value 1"
        case .text, .wideText: "A text, exactly as typed"
        case .textAnyCase, .wideTextAnyCase: "A text; small and capital letters are the same"
        case .bytes: "Bytes in hex, with ? for a gap"
        case .gap: "How many bytes do not matter"
        }
    }

    public static func name(_ order: ScanTogether.Order) -> String {
        switch order {
        case .given: "In this order"
        case .fitting: "Any order, usual places"
        case .any: "Any order, any place"
        }
    }

    /// What a result can be, in short, the likeliest first: "4, 1, 2 bytes, Float".
    public static func fits(_ types: ScanTypes) -> String {
        let all = ScanTypes.likely.filter(types.types.contains)
        var sizes: [Int] = []
        for type in all where !type.isDecimal && !sizes.contains(type.size) { sizes.append(type.size) }
        let whole = sizes.isEmpty ? [] : [sizes.map(String.init).joined(separator: ", ") + (sizes == [1] ? " byte" : " bytes")]
        let decimals = all.filter(\.isDecimal).map { $0 == .float ? "Float" : "Double" }
        return (all.first?.isDecimal == true ? decimals + whole : whole + decimals).joined(separator: ", ")
    }

    /// The type of one value, in short.
    public static func short(_ kind: KeptKind) -> String {
        switch kind {
        case .number(.float): "Float"
        case .number(.double): "Double"
        case .number(let type): type.size == 1 ? "1 byte" : "\(type.size) bytes"
        case .text(let form, _, _): name(form)
        case .bytes: "Bytes"
        case .ownType(let type): ScanWords.shown(type.name, max: 40)
        case .bits(let bits): bits.count == 1 ? "1 bit" : "\(bits.count) bits"
        }
    }

    public static func bit(_ bit: Int) -> String { "bit \(bit)" }

    static func bits(_ why: BitsFault, locale: Locale) -> String {
        switch why {
        case .number(.empty): "Type a number."
        case .number(.negative), .number(.tooLarge): "This number needs more than \(number(ScanBits.most, locale)) bits."
        case .number(.unfinished): "This number is not finished."
        case .number: "This is not a whole number."
        case .badCount: "Type how many bits the number has, from 1 to \(number(ScanBits.most, locale))."
        case .tooWide(let count): "This number does not fit into \(count == 1 ? "1 bit" : "\(number(count, locale)) bits")."
        }
    }

    static func together(_ fault: TogetherFault, place: String?, locale: Locale) -> String {
        let words = together(fault.reason, locale: locale)
        return place.map { "\($0): \(words)" } ?? words
    }

    private static func together(_ why: TogetherFault.Reason, locale: Locale) -> String {
        func count(_ number: Int) -> String { Self.number(number, locale) }
        switch why {
        case .empty: return "Type a value."
        case .tooLong(let limit): return "This line is too long: \(count(limit)) characters is the most."
        case .tooManyValues(let limit): return "These are too many values: \(count(limit)) is the most with this order."
        case .unknownWord: return "This is not one of the words of this line, such as 4:100 or F:1.5."
        case .twice: return "This may stand only once."
        case .unfinished: return "The quote at the end is missing."
        case .notRange: return "Type two numbers, the lower one first, such as 0 to 500."
        case .number(let refusal):
            return switch refusal {
            case .empty: "Type a number."
            case .notANumber: "This is not a number."
            case .unfinished: "This number is not finished."
            case .notWhole: "This kind holds whole numbers only."
            case .negative, .tooLarge: "This number is too large for this kind."
            case .tooSmall: "This number is too close to zero for this kind."
            case .tooManyDigits: "This number has too many digits."
            }
        case .pattern(let refusal): return pattern(refusal, refusal.isOfBytes ? .bytes : .text, locale: locale)
        case .newLine: return "A text here has to stand in one line."
        case .nothingBefore: return "There is no number of the same kind above with this place."
        case .severalAgain: return "Only one value may come again when there is room between the values."
        case .badGap(let limit): return "Type how many bytes to skip, from 1 to \(count(limit))."
        case .gapInAnyOrder: return "In any order nothing can be skipped. Say how many bytes all the values stand in."
        case .needsStretch: return "Type how many bytes all the values stand in."
        case .stretchTooShort(let needs): return "The values need at least \(count(needs)) bytes."
        case .stretchTooLong(let limit): return "Type at most \(count(limit)) bytes."
        case .badStep(let limit): return "Type a step from 1 to \(count(limit))."
        case .onlyAnything: return "This would be found everywhere. Type at least one value that is known."
        }
    }

    static func fewBits(_ count: Int) -> String {
        "\(count == 1 ? "One bit fits" : "Two bits fit") nearly everywhere, so this search will likely stop at its limit. Type more bits."
    }

    static func amount(_ bytes: UInt64?, of all: UInt64? = nil, locale: Locale) -> String {
        guard let bytes else { return "How much memory this looks through is not known yet." }
        if bytes == 0 { return "There is no memory to look through with these choices." }
        if let all { return "Looks through \(Self.bytes(bytes, .memory, locale)) of \(Self.bytes(all, .memory, locale)) of memory." }
        return "Looks through \(Self.bytes(bytes, .memory, locale)) of memory."
    }

    /// #3570
    package static let changedOnly = "Left out: pages that are still as they came from a file or library, and memory never used. If one of them changes for the first time after this search, the next searches do not find it."

    /// After a search that found nothing. Nil for the kinds from before.
    static func kindAdvice(_ shape: ValueShape, isFirst: Bool) -> String? {
        switch shape {
        case .allNumbers: isFirst ? "Start a new search in all pages, or for a value that is kept as text." : "Undo, then try Changed."
        case .bits: isFirst ? "Start a new search with fewer bits, or with ? for those you are not sure of." : "Undo, then try Changed."
        case .together: isFirst ? "Start a new search with fewer values, in any order, or within more bytes." : "Undo, then try Changed."
        default: nil
        }
    }
}

extension PatternRefusal {
    /// A text has none of these.
    var isOfBytes: Bool {
        switch self {
        case .notHex, .notBit, .halfByte, .onlyGaps: true
        case .empty, .tooLong: false
        }
    }
}
