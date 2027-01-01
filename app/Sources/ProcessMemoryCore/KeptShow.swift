import Foundation

/// #3377: how a row shows its value. The bytes and the kind of the row stay as they are.
public enum KeptShow: String, CaseIterable, Sendable {
    case usual, hex
    /// Every bit as 0 or 1, the highest first, a blank between bytes.
    case binary
    /// Whole numbers only: the highest bit as the sign, or as a number like the others.
    case signed, unsigned

    /// The kind whose text the value is shown as and typed as; of the same size.
    public func kind(for kind: ValueType) -> ValueType {
        switch (self, kind) {
        case (.signed, .uint8): .int8
        case (.signed, .uint16): .int16
        case (.signed, .uint32): .int32
        case (.signed, .uint64): .int64
        case (.unsigned, .int8): .uint8
        case (.unsigned, .int16): .uint16
        case (.unsigned, .int32): .uint32
        case (.unsigned, .int64): .uint64
        default: kind
        }
    }

    public func fits(_ kind: ValueType) -> Bool { self != .signed && self != .unsigned || !kind.isDecimal }
}

/// One line of "value = name". The value is text with a point as decimal mark, so it lasts when the row's kind changes.
public struct KeptChoice: Hashable, Sendable {
    public static let limit = 200
    static let locale = Locale(identifier: "en_US_POSIX")

    public let value: String
    public let name: String

    public init(value: String, name: String) { (self.value, self.name) = (value, name) }
}

public struct KeptChoiceFault: Error, Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case noEqualSign, noName
        case value(KeptMiss)
        case twice
        case tooMany(limit: Int)
    }

    /// 1 for the first line.
    public let line: Int
    public let reason: Reason
}

public extension KeptData {
    /// The bytes that this choice stands for; nil when its value is none of the row's kind (any more).
    func bytes(of choice: KeptChoice) -> [UInt8]? {
        try? KeptValue.bytes(choice.value, kind: kind, show: show, locale: KeptChoice.locale)
    }

    /// Of a text that a zero ends only that text counts, not what stands behind it. #3573: of a type of one's own the shown number counts, so
    /// that it works without a way back too.
    func choice(for bytes: [UInt8]) -> KeptChoice? {
        if let type = kind.asOwnType {
            guard let seen = type.shownNumber(bytes), let own = KeptValue.number(seen.bytes, seen.type) else { return nil }
            return choices.first { choice in
                (try? KeptValue.bytes(choice.value, kind: type.shown, hex: false, locale: KeptChoice.locale)).flatMap { KeptValue.number($0, type.shown) }.map { OwnType.isSame($0, own) } ?? false
            }
        }
        return choices.first { choice in
            guard let own = self.bytes(of: choice) else { return false }
            if case .text(_, _, true) = kind { return bytes.starts(with: own) }
            return kind.own(bytes) == own
        }
    }

    /// Reads one "value = name" a line, all or nothing. Lines without any text are passed over; of several equal signs the
    /// first one counts.
    func readChoices(_ text: String) throws(KeptChoiceFault) -> [KeptChoice] {
        var result: [KeptChoice] = [], known: Set<[UInt8]> = []
        for (at, line) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            guard !line.allSatisfy(\.isWhitespace) else { continue }
            func fault(_ reason: KeptChoiceFault.Reason) -> KeptChoiceFault { KeptChoiceFault(line: at + 1, reason: reason) }
            guard let sign = line.firstIndex(of: "=") else { throw fault(.noEqualSign) }
            let value = line[..<sign].trimmingCharacters(in: .whitespaces)
            let name = line[line.index(after: sign)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { throw fault(.noName) }
            guard result.count < KeptChoice.limit else { throw fault(.tooMany(limit: KeptChoice.limit)) }
            let bytes: [UInt8]
            do throws(KeptMiss) {
                // #3573: without a way back a name can be read, and never chosen.
                if let type = kind.asOwnType, !type.canBeWritten { bytes = try KeptValue.bytes(value, kind: type.shown, hex: false, locale: KeptChoice.locale) }
                else { bytes = try KeptValue.bytes(value, kind: kind, show: show, locale: KeptChoice.locale) }
            } catch { throw fault(.value(error)) }
            guard known.insert(bytes).inserted else { throw fault(.twice) }
            result.append(KeptChoice(value: value, name: name))
        }
        return result
    }

    var choicesText: String { choices.map { "\($0.value) = \($0.name)" }.joined(separator: "\n") }
}

public extension KeptValue {
    static func text(_ bytes: [UInt8], kind: ValueType, show: KeptShow, locale: Locale) -> String? {
        guard show == .binary else { return text(bytes, kind: show.kind(for: kind), hex: show == .hex, locale: locale) }
        guard bytes.count == kind.size else { return nil }
        return "0b" + bytes.reversed().map { byte in
            let digits = String(byte, radix: 2)
            return String(repeating: "0", count: 8 - digits.count) + digits
        }.joined(separator: " ")
    }

    /// What `text` gives can be typed back here too: in a binary row a text that begins with 0b is read as bits.
    static func bytes(_ text: String, kind: ValueType, show: KeptShow, locale: Locale) throws(KeptMiss) -> [UInt8] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard show == .binary, trimmed.lowercased().hasPrefix("0b") else {
            return try bytes(trimmed, kind: show.kind(for: kind), hex: show == .hex, locale: locale)
        }
        let digits = trimmed.dropFirst(2).filter { !$0.isWhitespace }
        guard !digits.isEmpty else { throw .typed(.unfinished) }
        guard digits.allSatisfy({ $0 == "0" || $0 == "1" }) else { throw .typed(.notANumber) }
        let short = digits.drop { $0 == "0" }
        guard short.count <= kind.size * 8 else { throw .typed(.tooLarge) }
        let bits = short.reduce(UInt64(0)) { $0 << 1 | ($1 == "1" ? 1 : 0) }
        return (0..<kind.size).map { UInt8(truncatingIfNeeded: bits >> (8 * UInt64($0))) }
    }

    static func change(_ text: String, own: [UInt8]?, kind: ValueType, show: KeptShow, locale: Locale, stops: Bool = false) throws(KeptMiss) -> [UInt8] {
        if show == .binary, text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("0b") {
            return try bytes(text, kind: kind, show: show, locale: locale)
        }
        return try change(text, own: own, kind: show.kind(for: kind), hex: show == .hex, locale: locale, stops: stops)
    }
}

public extension KeptWords {
    static func show(_ show: KeptShow) -> String {
        switch show {
        case .usual: "As Its Type"
        case .hex: "Hexadecimal"
        case .binary: "Binary (0 and 1)"
        case .signed: "With Sign"
        case .unsigned: "Without Sign"
        }
    }

    static func choices(_ fault: KeptChoiceFault, locale: Locale) -> String {
        let why = switch fault.reason {
        case .noEqualSign: "Write a value, an equal sign and a name, as in 1 = On."
        case .noName: "The name after the equal sign is missing."
        case .value(let reason): miss(reason)
        case .twice: "This value has a name already."
        case .tooMany(let limit): "A row can have \(limit.formatted(.number.locale(locale))) names at most."
        }
        return "Line \(fault.line.formatted(.number.locale(locale))): \(why)"
    }
}
