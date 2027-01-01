import Foundation

/// What a scan asks of a value. `up` and all below it, `unknown` apart, compare with the value of the last scan.
public enum RuleKind: String, CaseIterable, Sendable {
    case exact, more, less, between
    case same, changed, up, down, upBy, downBy
    case unknown
    /// #3484: a formula of the person, see `ScanFormula`. A rule with it is made by `ScanRule.init(formula:for:isFirst:)` only.
    case formula

    /// How many numbers the person types for it; the text of a formula is none.
    public var typedValues: Int {
        switch self {
        case .exact, .more, .less, .upBy, .downBy: 1
        case .between: 2
        case .same, .changed, .up, .down, .unknown, .formula: 0
        }
    }

    /// #3496: something is typed for it: a value or a formula.
    var isTyped: Bool { typedValues > 0 || self == .formula }

    /// Of a formula says `ScanRule.needsOldBytes`.
    public var needsOldBytes: Bool {
        switch self {
        case .same, .changed, .up, .down, .upBy, .downBy: true
        case .exact, .more, .less, .between, .unknown, .formula: false
        }
    }

    /// `same` and `changed` are the opposite of each other already, `unknown` asks nothing, and a formula has a "not" of its own.
    public var takesNot: Bool { self != .same && self != .changed && self != .unknown && self != .formula }

    public var takesPercent: Bool { self == .upBy || self == .downBy || self == .between }

    /// Whether a decimal is compared to as many digits as typed. The others compare plainly.
    public var takesRounding: Bool { self == .exact || self == .upBy || self == .downBy }

    /// Whether a text or bytes can be looked at with it: they have no more and no less.
    public var takesPattern: Bool { self == .exact || self == .same || self == .changed }
}

/// Which of the two fields was refused, and why.
public struct RuleRefusal: Error, Equatable, Sendable {
    public enum Field: Sendable { case first, second }
    public let field: Field
    public let reason: TypedValueRefusal
}

/// A rule for one type, or for a text or bytes, with what was typed read.
public struct ScanRule: Equatable, Sendable {
    public let subject: ScanSubject
    /// `uint8` for a text and for bytes: they are looked for at every byte.
    public let type: ValueType
    public let kind: RuleKind
    /// As typed, in the order of the fields, of `type`; nil where the rule takes none, and with percent.
    public let first: TypedValue?
    public let second: TypedValue?
    /// Turned round: what does not fit. A decimal that is "not a number", now or, where the rule compares, at the last
    /// scan, fits neither the rule nor its opposite: nothing can be said of it, and it would come up in every search.
    public let isNot: Bool
    /// The typed numbers are percent of the value at the last scan.
    public let isPercent: Bool
    /// For decimals only; `rounded` beside all else.
    public let rounding: DecimalRounding
    /// Set with `isPercent`.
    let share: ScanShare?
    /// What to find, one for each form of a text, in the order of `TextForm`; empty where nothing is typed.
    let patterns: [ScanPattern]
    /// #3435, all number types: a rule for each type that can hold what was typed.
    let parts: [ScanRule]
    let bits: ScanBits?
    let together: ScanTogether?
    /// #3484: with the kind `formula` only, and always then.
    public let formula: ScanFormula?
    /// #3589: the type of one's own that it was made from. Nothing that is looked for hangs on it.
    public internal(set) var own: ScanOwn?

    /// Texts the rule does not take are not looked at.
    public init(_ kind: RuleKind, type: ValueType, text: String = "", secondText: String = "", isNot: Bool = false,
                isPercent: Bool = false, rounding: DecimalRounding = .rounded, locale: Locale = .current) throws(RuleRefusal) {
        func read<T>(_ field: RuleRefusal.Field, _ body: (String) throws(TypedValueRefusal) -> T) throws(RuleRefusal) -> T? {
            guard kind.typedValues > (field == .first ? 0 : 1) else { return nil }
            do { return try body(field == .first ? text : secondText) } catch { throw RuleRefusal(field: field, reason: error) }
        }
        subject = .number(type)
        self.type = type
        self.kind = kind
        self.isNot = isNot
        self.isPercent = isPercent
        self.rounding = rounding
        patterns = []
        (parts, bits, together, formula) = ([], nil, nil, nil)
        if isPercent, kind.takesPercent {
            let part = { (text: String) throws(TypedValueRefusal) in try ScanShare.part(text, locale: locale) }
            let low = try read(.first, part), high = try read(.second, part)
            share = low.map { ScanShare($0, high) }
            (first, second) = (nil, nil)
        } else {
            let number = { (text: String) throws(TypedValueRefusal) in try TypedValue(text, as: type, rounding: rounding, locale: locale) }
            share = nil
            first = try read(.first, number)
            second = try read(.second, number)
        }
    }

    /// A text, in both forms at once. It is not looked at where the rule takes none.
    public init(_ kind: RuleKind, searchText: String, ignoresCase: Bool = false,
                isNot: Bool = false) throws(PatternRefusal) {
        var patterns: [ScanPattern] = []
        if kind.typedValues > 0 {
            for form in TextForm.allCases { patterns.append(try .text(searchText, form, ignoresCase: ignoresCase)) }
        }
        self.init(kind, .text, patterns, isNot)
    }

    /// Bytes with gaps: "48 8B ?? 05", "4? ?B".
    public init(_ kind: RuleKind, searchBytes: String, isNot: Bool = false) throws(PatternRefusal) {
        self.init(kind, .bytes, kind.typedValues > 0 ? [try .bytes(searchBytes)] : [], isNot)
    }

    /// #3435: a number as each type at once. A type that cannot hold a typed number is left out, with "not" too; it is
    /// refused when none is left. A whole number counts with a sign and without, so 200 is looked for in one byte too.
    public init(_ kind: RuleKind, allNumbers text: String, secondText: String = "", isNot: Bool = false, isPercent: Bool = false,
                rounding: DecimalRounding = .rounded, locale: Locale = .current) throws(RuleRefusal) {
        var parts: [ScanRule] = [], refusal: RuleRefusal?
        for type in ValueType.allCases {
            do throws(RuleRefusal) {
                parts.append(try ScanRule(kind, type: type, text: text, secondText: secondText, isNot: isNot, isPercent: isPercent,
                                          rounding: type.isDecimal ? rounding : .rounded, locale: locale))
            } catch { refusal = error }
        }
        // The last one is that of the type that takes the most.
        if parts.isEmpty, let refusal { throw refusal }
        self.init(kind, .allNumbers, [], isNot, isPercent: isPercent, rounding: rounding, parts: parts)
    }

    /// #3435: a run of bits, "1?0"; see `ScanBits`.
    public init(_ kind: RuleKind, searchBits: String, isNot: Bool = false) throws(PatternRefusal) {
        let bits = kind.typedValues > 0 ? try ScanBits(searchBits) : nil
        self.init(kind, .bits, bits?.patterns ?? [], isNot, bits: bits)
    }

    /// #3435: several values that stand together, as `ScanTogether.line` writes them.
    public init(_ kind: RuleKind, searchLine: String, isNot: Bool = false) throws(TogetherFault) {
        self.init(kind, .together, [], isNot, together: kind.typedValues > 0 ? try ScanTogether(line: searchLine) : nil)
    }

    /// #3484: a formula, for one type of number. `isFirst`: for a first search, where `before` is a mistake with its place;
    /// the session refuses such a rule too.
    public init(formula text: String, for subject: ScanSubject, isFirst: Bool = false) throws(FormulaMistake) {
        guard case .number(let type) = subject else { throw FormulaMistake(reason: .oneTypeOnly, range: 0..<text.utf16.count) }
        formula = try ScanFormula(text, type: type, isFirst: isFirst)
        (self.subject, self.type, kind) = (subject, type, .formula)
        (first, second, isNot, isPercent, rounding, share) = (nil, nil, false, false, .rounded, nil)
        (patterns, parts, bits, together) = ([], [], nil, nil)
    }

    private init(_ kind: RuleKind, _ subject: ScanSubject, _ patterns: [ScanPattern], _ isNot: Bool, isPercent: Bool = false,
                 rounding: DecimalRounding = .rounded, parts: [ScanRule] = [], bits: ScanBits? = nil, together: ScanTogether? = nil) {
        self.subject = subject
        type = .uint8
        self.kind = kind
        (first, second, share, self.isPercent, self.rounding) = (nil, nil, nil, isPercent, rounding)
        (self.parts, self.bits, self.together, formula) = (parts, bits, together, nil)
        self.isNot = isNot
        self.patterns = patterns
    }

    public var needsOldBytes: Bool { kind.needsOldBytes || isPercent || formula?.usesBefore == true }

    private var takesNumbers: Bool { subject.isNumber || subject == .allNumbers }

    /// False when its parts contradict each other. The session refuses such a rule.
    public var makesSense: Bool {
        (kind == .formula) == (formula != nil) && (!isNot || kind.takesNot)
            && (!isPercent || kind.takesPercent) && (!isPercent || takesNumbers) && (takesNumbers || kind.takesPattern)
            && (rounding == .rounded || (type.isDecimal || subject == .allNumbers) && kind.takesRounding && !isPercent)
    }
}
