import Foundation

/// The size and form of a number as a person chooses it, or a text, or bytes. The sign is a choice beside a number.
public enum ValueShape: CaseIterable, Sendable {
    case whole1, whole2, whole4, whole8, float, double
    case text, bytes
    /// #3447: a number as each type at once; single bits; several values that stand together.
    case allNumbers, bits, together

    /// One type of number.
    public var isNumber: Bool {
        switch self {
        case .whole1, .whole2, .whole4, .whole8, .float, .double: true
        case .text, .bytes, .allNumbers, .bits, .together: false
        }
    }
    /// Numbers are typed for it, and all rules take it.
    var takesNumbers: Bool { isNumber || self == .allNumbers }
    /// #3447: it says by itself which places are looked at.
    public var setsStep: Bool { self == .allNumbers || self == .bits || self == .together }

    /// One byte for a text and for bytes, as in `ScanRule`.
    public func type(withSign: Bool) -> ValueType {
        switch self {
        case .whole1: withSign ? .int8 : .uint8
        case .whole2: withSign ? .int16 : .uint16
        case .whole4: withSign ? .int32 : .uint32
        case .whole8: withSign ? .int64 : .uint64
        case .float: .float
        case .double: .double
        case .text, .bytes, .allNumbers, .bits, .together: .uint8
        }
    }
}

extension ValueType {
    public var shape: ValueShape {
        switch self {
        case .int8, .uint8: .whole1
        case .int16, .uint16: .whole2
        case .int32, .uint32: .whole4
        case .int64, .uint64: .whole8
        case .float: .float
        case .double: .double
        }
    }

    /// Decimals always have one.
    public var hasSign: Bool { self != .uint8 && self != .uint16 && self != .uint32 && self != .uint64 }
}

/// What is wrong with an address field.
public enum AddressFault: Error, Equatable, Sendable {
    case refused(TypedValueRefusal)
    /// Said at the end field.
    case endBeforeStart
    /// Said at the end field: not one value fits in between.
    case noRoom
}

/// Why a value field is refused, by what is typed there.
enum ValueFault: Error, Equatable {
    case number(TypedValueRefusal)
    case percent(TypedValueRefusal)
    case pattern(PatternRefusal)
    /// #3447
    case bits(BitsFault), together(TogetherFault)
    /// #3496
    case formula(FormulaMistake)
    /// #3589: with the rule it was asked for.
    case own(OwnTypeSearchFault, RuleKind)

    var isEmpty: Bool {
        switch self {
        case .number(let why), .percent(let why), .bits(.number(let why)): why == .empty
        case .pattern(let why): why == .empty
        case .together(let why): why.reason == .empty
        case .formula(let why): why.reason == .empty
        case .bits, .own: false
        }
    }
}

/// Everything a person types and chooses in the panel. Texts stay as typed; the only thing that rewrites them is Hex.
public struct ScanFields: Equatable, Sendable {
    public internal(set) var value = ""
    public internal(set) var secondValue = ""
    public internal(set) var shape = ValueShape.whole4
    /// Kept while a decimal is chosen, for the way back.
    public internal(set) var withSign = true
    public internal(set) var rule = RuleKind.exact
    /// Look for what does not fit. Off again with a rule that has its opposite in the list.
    public internal(set) var isNot = false
    /// The values are percent of the value before. Off again with a rule that takes none.
    public internal(set) var isPercent = false
    /// For a text: a letter fits small and capital.
    public internal(set) var ignoresCase = false
    /// The two values are typed and shown in hex. Never on for decimals, percent, texts and bytes.
    public internal(set) var isHex = false
    /// Empty means: from the first address.
    public internal(set) var start = ""
    /// Empty means: to the last address.
    public internal(set) var end = ""
    public internal(set) var everyByte = false
    /// Decimals only. Kept while the rule compares plainly, for the way back.
    public internal(set) var rounding = DecimalRounding.rounded
    /// The last hex digits of the addresses to look at, in place of the step. Empty means: any. Never there beside a text
    /// or bytes.
    public internal(set) var ending = ""
    public internal(set) var pages = RegionFilter.usual
    /// #3447: bits typed as a number, of so many.
    public internal(set) var asNumber = false
    public internal(set) var bitCount = "8"
    /// Several values. `value` keeps what was typed for the other kinds.
    public internal(set) var table = ScanTable()
    /// #3496: a formula, as typed; `value` keeps what was typed for the other rules, and the other way round.
    public internal(set) var formula = ""
    /// #3589: a type of one's own; `shape` is that of its number in memory then.
    var ownKind: ScanOwnKind?
    var ownAsked: ScanOwnAsked?

    public init() {}

    public var type: ValueType { own?.type ?? shape.type(withSign: withSign) }
    public var step: Int { everyByte ? 1 : type.size }
    /// What stands in the first field.
    public var typed: String { rule == .formula ? formula : shape == .together ? table.line : value }
    /// Whether the formula asks for the value before. No other word of a formula has these letters in it, so this holds for each one
    /// that can be read, and while one is typed.
    var asksBefore: Bool { rule == .formula && formula.lowercased().contains("before") }
    public var hasHex: Bool { shape.isNumber && !type.isDecimal && !isPercent && rule != .formula && ownKind == nil }   // a formula says 0xFF itself

    /// Whether the switch stands beside this rule. A first search for all that is not a text would hold nearly every byte.
    func takesNot(isNext: Bool) -> Bool { rule.takesNot && (shape.isNumber || isNext) }
    /// What the engine and the tool read. For bits it is asked only when it reads.
    func searched(_ typed: String, locale: Locale) -> String {
        switch shape {
        case .bits: asNumber ? (try? ScanBits.text(typed, count: bitCount, locale: locale)) ?? "" : typed
        case .together: table.line
        default: typed
        }
    }
    var hasDecimals: Bool { typedType.isDecimal || shape == .allNumbers }
    func takesPercent(isNext: Bool) -> Bool { rule.takesPercent && shape.takesNumbers && isNext && ownKind == nil }
    /// Whether the chosen rounding counts now.
    var takesRounding: Bool { hasDecimals && rule.takesRounding && !isPercent }

    // MARK: Values

    /// The rule as the engine takes it. `ScanRule` and `TypedValue` do the reading.
    func scanRule(isFirst: Bool, locale: Locale) throws -> ScanRule {
        if let own { return try ownAnswer(own, locale).get() }
        if rule == .formula { return try ScanRule(formula: formula, for: .number(type), isFirst: isFirst) }
        return switch shape {
        case .text: try ScanRule(rule, searchText: value, ignoresCase: ignoresCase, isNot: isNot)
        case .bytes: try ScanRule(rule, searchBytes: value, isNot: isNot)
        case .allNumbers:
            try ScanRule(rule, allNumbers: value, secondText: secondValue, isNot: isNot, isPercent: isPercent,
                         rounding: takesRounding ? rounding : .rounded, locale: locale)
        case .bits: try ScanRule(rule, searchBits: searched(value, locale: locale), isNot: isNot)
        case .together: try ScanRule(rule, searchLine: table.line, isNot: isNot)
        default:
            try ScanRule(rule, type: type, text: isHex ? Self.hexed(value) : value,
                         secondText: isHex ? Self.hexed(secondValue) : secondValue, isNot: isNot, isPercent: isPercent,
                         rounding: takesRounding ? rounding : .rounded, locale: locale)
        }
    }

    /// The same as `refusal`, for whatever the fields hold now.
    func fault(_ field: RuleRefusal.Field, isFirst: Bool, locale: Locale) -> ValueFault? {
        if let own { return ownFault(own, field, locale: locale) }
        if rule == .formula, field == .first {
            do throws(FormulaMistake) { _ = try ScanRule(formula: formula, for: .number(type), isFirst: isFirst); return nil } catch { return .formula(error) }
        }
        guard rule.typedValues > (field == .first ? 0 : 1) else { return nil }
        if shape == .together { return table.fault.map(ValueFault.together) }
        if shape == .bits, asNumber {
            do throws(BitsFault) { _ = try ScanBits.text(value, count: bitCount, locale: locale); return nil } catch {
                // That one is said beside the count.
                return error == .badCount ? nil : .bits(error)
            }
        }
        if shape == .bits {
            do throws(PatternRefusal) { _ = try ScanBits(value); return nil } catch { return .pattern(error) }
        }
        if !shape.takesNumbers {
            do throws(PatternRefusal) {
                _ = shape == .text ? try ScanPattern.text(value, .utf8, ignoresCase: false) : try ScanPattern.bytes(value)
                return nil
            } catch { return .pattern(error) }
        }
        guard isPercent else { return refusal(field, locale: locale).map(ValueFault.number) }
        do throws(TypedValueRefusal) {
            _ = try ScanShare.part(field == .first ? value : secondValue, locale: locale)
            return nil
        } catch { return .percent(error) }
    }

    /// Bytes the shortest hit takes; 1 while a text or pattern cannot be read, which is said beside it.
    private var shortest: Int {
        switch shape {
        case .text: TextForm.allCases.compactMap { try? ScanPattern.text(value, $0, ignoresCase: false).count }.min() ?? 1
        case .bytes: (try? ScanPattern.bytes(value).count) ?? 1
        case .bits: (try? ScanBits(searched(value, locale: Self.plain)).count).map { ($0 + 7) / 8 } ?? 1
        case .together: table.together?.width ?? 1
        default: type.size
        }
    }

    /// Why this field is refused on its own, whatever the other one says. Nil when the rule does not take it.
    func refusal(_ field: RuleRefusal.Field, as type: ValueType? = nil, locale: Locale) -> TypedValueRefusal? {
        guard rule.typedValues > (field == .first ? 0 : 1) else { return nil }
        let text = field == .first ? value : secondValue
        if shape == .allNumbers {
            do throws(RuleRefusal) {
                _ = try ScanRule(.exact, allNumbers: text, locale: locale)
                // Two that are numbers have Double in common: it takes whatever a whole type takes.
                return nil
            } catch { return error.reason }
        }
        do {
            _ = try TypedValue(isHex ? Self.hexed(text) : text, as: type ?? typedType, locale: locale)
            return nil
        } catch { return error }
    }

    /// The kind that takes what was typed here: the smallest first, and of two the one with the sign as chosen. One
    /// that takes the other value too goes before it, or two offers could send a person back and forth.
    func offer(_ field: RuleRefusal.Field, locale: Locale) -> ValueType? {
        guard shape.isNumber, !isPercent, ownKind == nil else { return nil }
        let kinds: [ValueType]
        switch refusal(field, locale: locale) {
        case .notWhole: kinds = [.float, .double]
        case .negative, .tooLarge, .tooSmall:
            kinds = type.isDecimal ? [.double] : [ValueShape.whole1, .whole2, .whole4, .whole8].flatMap {
                [$0.type(withSign: withSign), $0.type(withSign: !withSign)]
            }
        case .empty, .notANumber, .unfinished, .tooManyDigits, nil: return nil
        }
        let fitting = kinds.filter { refusal(field, as: $0, locale: locale) == nil }
        let other: RuleRefusal.Field = field == .first ? .second : .first
        return fitting.first { refusal(other, as: $0, locale: locale) == nil } ?? fitting.first
    }

    mutating func choose(_ type: ValueType, locale: Locale) {
        if type.isDecimal { setHex(false, locale: locale) } else { withSign = type.hasSign }
        (shape, ownKind) = (type.shape, nil)
    }

    /// Going to a text or to bytes, and back, leaves every letter as it stands: "FF" typed as hex is "FF".
    mutating func choose(_ shape: ValueShape, locale: Locale) {
        if self.shape.isNumber, shape.isNumber { return choose(shape.type(withSign: withSign), locale: locale) }
        if shape == .allNumbers || shape == .bits { setHex(false, locale: locale) }
        if shape == .together, let kind = tableKind { table.begin(kind, isHex ? Self.hexed(value) : value, locale: locale) }
        (isHex, ownKind) = (false, nil)
        self.shape = shape
    }

    /// The kind that a line of the table has for what is typed now; nil: it does not go there.
    private var tableKind: ScanTableKind? {
        // A value that a type of one's own shows is another one in memory.
        guard !value.isEmpty, ownKind == nil else { return nil }
        return switch shape {
        case .whole1: .whole1
        case .whole2: .whole2
        case .whole4, .allNumbers: .whole4
        case .whole8: .whole8
        case .float: .float
        case .double: .double
        case .text: ignoresCase ? .textAnyCase : .text
        case .bytes: .bytes
        case .bits, .together: nil
        }
    }

    /// The same bits in the other writing. What cannot be read stays as it is.
    mutating func setAsNumber(_ on: Bool, locale: Locale) {
        guard on != asNumber else { return }
        if on {
            if let bits = try? ScanBits(value), let number = bits.number { (value, bitCount) = ("\(number)", "\(bits.count)") }
        } else if let text = try? ScanBits.text(value, count: bitCount, locale: locale) { value = text }
        asNumber = on
    }

    var countFault: BitsFault? { shape == .bits && rule.typedValues > 0 && asNumber && ScanBits.count(bitCount) == nil ? .badCount : nil }

    /// Bits hold whole numbers only, which read the same everywhere.
    private static let plain = Locale(identifier: MemorySearch.locale)

    /// Bits that have to fit, when so few do that the search finds nearly every byte; nil: it does not.
    var fewBits: Int? {
        guard shape == .bits, rule == .exact, let bits = try? ScanBits(searched(value, locale: Self.plain)), bits.known <= 2 else { return nil }
        return bits.known
    }

    /// The same numbers in the other writing. A text that is no whole number stays as it is.
    mutating func setHex(_ on: Bool, locale: Locale) {
        guard on != isHex else { return }
        func rewritten(_ text: String) -> String {
            let read = isHex ? Self.hexed(text) : text
            // The widest kinds, so 300 for one byte is converted too and not read as hex 300 from then on.
            for type in [ValueType.int64, .uint64] {
                guard case .whole(let number)? = (try? TypedValue(read, as: type, locale: locale))?.number else { continue }
                return on ? (number < 0 ? "-" : "") + String(number.magnitude, radix: 16, uppercase: true) : "\(number)"
            }
            return text
        }
        (value, secondValue) = (rewritten(value), rewritten(secondValue))
        isHex = on
    }

    /// Puts 0x before each number that has none, for `TypedValue`: "-FF + 10" is "-0xFF + 0x10".
    static func hexed(_ text: String) -> String {
        let chars = Array(text)
        var result = "", isNumberNext = true
        for (index, char) in chars.enumerated() {
            if char == "+" || char == "-" || char == "\u{2212}" {
                isNumberNext = true
            } else if isNumberNext, !char.isWhitespace {
                let hasMark = char == "0" && index + 1 < chars.count && (chars[index + 1] == "x" || chars[index + 1] == "X")
                if !hasMark { result += "0x" }
                isNumberNext = false
            }
            result.append(char)
        }
        return result
    }

    // MARK: Addresses

    private static func bare(_ text: String) -> String { text.filter { !$0.isWhitespace && $0 != "_" } }

    var hasEnding: Bool { shape.isNumber && !Self.bare(ending).isEmpty }

    /// Nil when none is typed.
    private func readEnding() throws(EndingFault) -> ScanEnding? { hasEnding ? try ScanEnding(Self.bare(ending)) : nil }

    var endingFault: EndingFault? {
        do { _ = try readEnding(); return nil } catch { return error }
    }

    /// A preset says which kinds; changed or not is another question.
    mutating func choose(pages kinds: RegionFilter) {
        let changedOnly = pages.changedOnly
        pages = kinds
        pages.changedOnly = changedOnly
    }

    func area() throws -> ScanArea { ScanArea(range: try range(), ending: try readEnding(), pages: pages) }

    /// Nil when the field is empty.
    private static func address(_ text: String) throws(AddressFault) -> UInt64? {
        let bare = bare(text)
        if bare.isEmpty { return nil }
        do throws(TypedValueRefusal) {
            guard case .whole(let number) = try TypedValue(hexed(bare), as: .uint64).number else { return nil }
            return UInt64(exactly: number)
        } catch { throw .refused(error) }
    }

    var startFault: AddressFault? {
        do { _ = try Self.address(start); return nil } catch { return error }
    }

    /// The end alone when the start cannot be read: that is said there.
    var endFault: AddressFault? {
        do {
            _ = try Self.address(end)
            if startFault == nil { _ = try range() }
            return nil
        } catch { return error }
    }

    /// #3447: nil when an address cannot be read.
    public var searchedRange: ScanRange? { try? range() }

    /// The first address is moved up to a full step, so the usual step finds values where programs put them. With an
    /// ending it stays: the search goes to the first such address by itself.
    func range() throws(AddressFault) -> ScanRange {
        let start = try Self.address(start) ?? ScanRange.all.start, end = try Self.address(end) ?? ScanRange.all.end
        guard start < end else { throw .endBeforeStart }
        if let ending = try? readEnding() {
            guard let first = ending.first(from: start), first < end, end - first >= UInt64(shortest) else { throw .noRoom }
            return ScanRange(start: start, end: end)
        }
        let step = UInt64(step), beyond = start % step
        let (moved, over) = start.addingReportingOverflow(beyond == 0 ? 0 : step - beyond)
        guard !over, moved < end, end - moved >= UInt64(shortest) else { throw .noRoom }
        return ScanRange(start: moved, end: end)
    }
}
