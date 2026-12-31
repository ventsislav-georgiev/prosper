import Foundation

/// #3403: how many bytes a text or a row of bytes has, whatever its signs are.
public struct KeptLength: Hashable, Sendable {
    /// As much as a field of a structure can have.
    public static let limit = 65_536
    public let bytes: Int

    /// Nil outside of 1 to `limit`.
    public init?(_ bytes: Int) {
        guard (1...Self.limit).contains(bytes) else { return nil }
        self.bytes = bytes
    }
}

/// What lies at the address of a row.
public enum KeptKind: Hashable, Sendable {
    case number(ValueType)
    /// The length is in bytes, for UTF-16 too: two or four for each sign. `isEnded`: a zero ends the text, and what stands behind
    /// it in the row does not belong to it.
    case text(TextForm, KeptLength, isEnded: Bool)
    case bytes(KeptLength)

    public var size: Int {
        switch self {
        case .number(let type): type.size
        case .text(_, let length, _), .bytes(let length): length.bytes
        }
    }

    public var isNumber: Bool { if case .number = self { true } else { false } }

    /// The word for it in a file and in copied rows. The length stands beside it.
    var word: String {
        switch self {
        case .number(let type): type.rawValue
        case .text(let form, _, _): form.rawValue
        case .bytes: Self.bytesWord
        }
    }

    static let bytesWord = "bytes"
}

public extension KeptShow {
    /// Texts and rows of bytes have one look only.
    func fits(_ kind: KeptKind) -> Bool {
        if case .number(let type) = kind { fits(type) } else { self == .usual }
    }
}

private extension TextForm {
    /// Bytes of its smallest part, and of the zero that ends a text.
    var unit: Int { self == .utf8 ? 1 : 2 }
}

/// Texts and rows of bytes:
/// - A text shows its signs. Bytes that are none show as U+FFFD, and so does the odd byte at the end of a UTF-16 row. That sign
///   cannot be typed back: nobody can tell which bytes it stood for.
/// - A row of bytes shows "0A 1B"; typed with blanks or without.
/// - What is typed may be shorter than the row. Then only its own bytes are given back, for a text that a zero ends with that
///   zero where there is room for it. What stands behind them stays.
public extension KeptValue {
    /// Nil when the bytes are not exactly as many as the kind has.
    static func text(_ bytes: [UInt8], kind: KeptKind, show: KeptShow, locale: Locale) -> String? {
        guard bytes.count == kind.size else { return nil }
        switch kind {
        case .number(let type): return text(bytes, kind: type, show: show, locale: locale)
        case .bytes: return row(bytes)
        case .text(let form, _, let isEnded):
            var end = bytes.count
            if isEnded {
                let units = stride(from: 0, through: bytes.count - form.unit, by: form.unit)
                end = units.first { bytes[$0] == 0 && bytes[$0 + form.unit - 1] == 0 } ?? end
            }
            return form.text(Array(bytes[..<end])) + (end % form.unit == 0 ? "" : "\u{FFFD}")
        }
    }

    /// The bytes to write from the row's address on: all of a number, never more than the kind has.
    static func bytes(_ text: String, kind: KeptKind, show: KeptShow, locale: Locale) throws(KeptMiss) -> [UInt8] {
        switch kind {
        case .number(let type): return try bytes(text, kind: type, show: show, locale: locale)
        case .bytes(let length): return try row(text, length)
        case .text(let form, let length, let isEnded):
            var result: [UInt8] = []
            for scalar in text.unicodeScalars {
                guard scalar != "\u{FFFD}" else { throw .brokenText }
                result += form.bytes(scalar)
                guard result.count <= length.bytes else { throw .longerThanRow }
            }
            if isEnded, result.count + form.unit <= length.bytes { result += [UInt8](repeating: 0, count: form.unit) }
            guard !result.isEmpty else { throw .typed(.empty) }
            return result
        }
    }

    /// Only numbers calculate: "+5" is a text like any other.
    static func change(_ text: String, own: [UInt8]?, kind: KeptKind, show: KeptShow, locale: Locale, stops: Bool = false) throws(KeptMiss) -> [UInt8] {
        guard case .number(let type) = kind else { return try bytes(text, kind: kind, show: show, locale: locale) }
        return try change(text, own: own, kind: type, show: show, locale: locale, stops: stops)
    }

    /// "0A 1B".
    internal static func row(_ bytes: [UInt8]) -> String {
        let digits = Array("0123456789ABCDEF".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count * 3)
        for byte in bytes {
            if !out.isEmpty { out.append(0x20) }
            out += [digits[Int(byte >> 4)], digits[Int(byte & 0xF)]]
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// As the search reads them, but longer, and without gaps: what would be written has to be known.
    internal static func row(_ text: String, _ length: KeptLength) throws(KeptMiss) -> [UInt8] {
        var bytes: [UInt8] = [], place = 0, open: (value: UInt8, at: Int)?
        for char in text {
            place += 1
            if char.isWhitespace {
                if let open { throw .halfByte(at: open.at) }
                continue
            }
            guard char.isASCII, let digit = char.hexDigitValue else { throw .notHex(at: place) }
            guard bytes.count < length.bytes else { throw .longerThanRow }
            if let first = open {
                bytes.append(first.value << 4 | UInt8(digit))
                open = nil
            } else {
                open = (UInt8(digit), place)
            }
        }
        if let open { throw .halfByte(at: open.at) }
        guard !bytes.isEmpty else { throw .typed(.empty) }
        return bytes
    }
}
