import Foundation

/// What a scan asks of a value. `up` and all below it, `unknown` apart, compare with the value of the last scan.
public enum RuleKind: String, CaseIterable, Sendable {
    case exact, more, less, between
    case same, changed, up, down, upBy, downBy
    case unknown

    /// How many numbers the person types for it.
    public var typedValues: Int {
        switch self {
        case .exact, .more, .less, .upBy, .downBy: 1
        case .between: 2
        case .same, .changed, .up, .down, .unknown: 0
        }
    }

    public var needsOldBytes: Bool {
        switch self {
        case .same, .changed, .up, .down, .upBy, .downBy: true
        case .exact, .more, .less, .between, .unknown: false
        }
    }
}

/// Which of the two fields was refused, and why.
public struct RuleRefusal: Error, Equatable, Sendable {
    public enum Field: Sendable { case first, second }
    public let field: Field
    public let reason: TypedValueRefusal
}

/// A rule for one type, with its typed numbers read. All of its numbers are of `type`.
public struct ScanRule: Equatable, Sendable {
    public let type: ValueType
    public let kind: RuleKind
    /// As typed, in the order of the fields; nil where the rule takes none.
    public let first: TypedValue?
    public let second: TypedValue?

    /// Texts the rule does not take are not looked at.
    public init(_ kind: RuleKind, type: ValueType, text: String = "", secondText: String = "",
                locale: Locale = .current) throws(RuleRefusal) {
        func read(_ text: String, _ field: RuleRefusal.Field) throws(RuleRefusal) -> TypedValue {
            do { return try TypedValue(text, as: type, locale: locale) } catch {
                throw RuleRefusal(field: field, reason: error)
            }
        }
        self.type = type
        self.kind = kind
        first = try kind.typedValues > 0 ? read(text, .first) : nil
        second = try kind.typedValues > 1 ? read(secondText, .second) : nil
    }
}
