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

/// #3457: a run of bits: its lowest one is this bit of the byte at the address, and it goes on in the bytes behind it (see `ScanBits`).
public struct KeptBits: Hashable, Sendable {
    public let first: Int, count: Int

    /// Nil outside of 0 to 7, and of 1 to `ScanBits.most`.
    public init?(first: Int, count: Int) {
        guard (0..<8).contains(first), (1...ScanBits.most).contains(count) else { return nil }
        (self.first, self.count) = (first, count)
    }

    /// The bytes that it touches: at most 9.
    public var size: Int { (first + count + 7) / 8 }

    /// As many as `size`; a bit that is on belongs to the row.
    package var mask: [UInt8] { bytes((UInt128(1) << UInt128(count)) - 1) }

    private func bytes(_ run: UInt128) -> [UInt8] {
        let wide = run << UInt128(first)
        return (0..<size).map { UInt8(truncatingIfNeeded: wide >> UInt128(8 * $0)) }
    }

    /// The bits of the row out of `own`, all others out of `there`; nought where that has none.
    func joined(_ own: [UInt8], over there: [UInt8]) -> [UInt8] {
        let mask = mask
        return own.indices.map { at in
            let mine = at < mask.count ? mask[at] : 0
            return own[at] & mine | (at < there.count ? there[at] : 0) & ~mine
        }
    }

    /// Typed as in the search, the highest first, but all of them and none left open. The neighbors are nought.
    func bytes(_ text: String) throws(KeptMiss) -> [UInt8] {
        var run: UInt128 = 0, known = 0, place = 0
        for char in text {
            place += 1
            if char.isWhitespace { continue }
            guard char == "0" || char == "1" else { throw .notBit(at: place) }
            guard known < count else { throw .bitCount(count) }
            known += 1
            run = run << 1 | (char == "1" ? 1 : 0)
        }
        guard known > 0 else { throw .typed(.empty) }
        guard known == count else { throw .bitCount(count) }
        return bytes(run)
    }
}

/// What lies at the address of a row.
public enum KeptKind: Hashable, Sendable {
    case number(ValueType)
    /// The length is in bytes, for UTF-16 too: two or four for each sign. `isEnded`: a zero ends the text, and what stands behind
    /// it in the row does not belong to it.
    case text(TextForm, KeptLength, isEnded: Bool)
    case bytes(KeptLength)
    case bits(KeptBits)
    /// #3568: with all it needs by itself.
    case ownType(OwnType)

    /// All bytes that are touched: of bits those of their neighbors too.
    public var size: Int {
        switch self {
        case .number(let type): type.size
        case .text(_, let length, _), .bytes(let length): length.bytes
        case .bits(let bits): bits.size
        case .ownType(let type): type.type.size
        }
    }

    public var isNumber: Bool { if case .number = self { true } else { false } }

    /// #3590: what is typed may be shorter than the row: a text or bytes.
    public var hasRoom: Bool {
        switch self {
        case .text, .bytes: true
        case .number, .bits, .ownType: false
        }
    }

    /// The word for it in a file and in copied rows. The length stands beside it.
    var word: String {
        switch self {
        case .number(let type): type.rawValue
        case .text(let form, _, _): form.rawValue
        case .bytes: Self.bytesWord
        case .bits: Self.bitsWord
        // Whoever does not have the type can still show the number in memory.
        case .ownType(let type): type.type.rawValue
        }
    }

    static let bytesWord = "bytes", bitsWord = "bits"

    /// What belongs to the row of these bytes, as many as they are: the neighbors of its bits are nought. For comparing.
    package func own(_ bytes: [UInt8]) -> [UInt8] { if case .bits(let bits) = self { bits.joined(bytes, over: []) } else { bytes } }

    /// `bytes` as they are to be written where `there` lies now: the neighbors of the bits stay as they are there.
    package func joined(_ bytes: [UInt8], over there: [UInt8]) -> [UInt8] { if case .bits(let bits) = self { bits.joined(bytes, over: there) } else { bytes } }
}

public extension KeptShow {
    /// Texts, rows of bytes, bits and own types have one look only.
    func fits(_ kind: KeptKind) -> Bool {
        if case .number(let type) = kind { fits(type) } else { self == .usual }
    }
}

// MARK: - room in a row (#3590)

public extension KeptWords {
    static let textHint = "A text, or bytes, shorter than the row leave the rest of it as it is. What is longer is not written."
    static func length(_ locale: Locale) -> String { "The length is a number from 1 to \(KeptLength.limit.formatted(.number.locale(locale)))." }

    /// What becomes of a typed text, or of bytes, that does not fill its row; said while it is typed. Nil: it fills it, or cannot be read.
    static func room(_ text: String, _ kind: KeptKind, locale: Locale) -> String? {
        func bytes(_ count: Int) -> String { count == 1 ? "1 byte" : "\(count.formatted(.number.locale(locale))) bytes" }
        let size = kind.size, plain: KeptKind, zero: Int
        switch kind {
        case .text(let form, let length, let isEnded): (plain, zero) = (.text(form, length, isEnded: false), isEnded ? form.unit : 0)
        case .bytes: (plain, zero) = (kind, 0)
        case .number, .bits, .ownType: return nil
        }
        let count: Int
        do throws(KeptMiss) { count = try KeptValue.bytes(text, kind: plain, show: .usual, locale: locale).count } catch {
            return error == .longerThanRow ? "This is longer than the row, which has \(bytes(size)), so it will not be written. Type in the menu of the row makes it longer." : nil
        }
        guard count + zero <= size else { return "There is no room for the zero that ends the text, so none is written behind it." }
        let rest = size - count - zero
        guard rest > 0 else { return nil }
        return "This is shorter than the row. " + (zero > 0 ? "A zero is written behind it. " : "")
            + (rest == 1 ? "The last byte stays as it is." : "The last \(bytes(rest)) stay as they are.")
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
        case .bits(let bits): return ScanSought.bits(bytes, from: bits.first, count: bits.count)
        // Nil too where the formula has no answer, see `KeptList.whyNoText`.
        case .ownType(let type): return try? type.text(bytes, locale: locale)
        case .text(let form, _, let isEnded):
            var end = bytes.count
            if isEnded {
                let units = stride(from: 0, through: bytes.count - form.unit, by: form.unit)
                end = units.first { bytes[$0] == 0 && bytes[$0 + form.unit - 1] == 0 } ?? end
            }
            return form.text(Array(bytes[..<end])) + (end % form.unit == 0 ? "" : "\u{FFFD}")
        }
    }

    /// The bytes to write from the row's address on: all of a number, never more than the kind has. Of bits only the row's own are
    /// said, and the others are nought: `change` joins them.
    static func bytes(_ text: String, kind: KeptKind, show: KeptShow, locale: Locale) throws(KeptMiss) -> [UInt8] {
        switch kind {
        case .number(let type): return try bytes(text, kind: type, show: show, locale: locale)
        case .bytes(let length): return try row(text, length)
        case .bits(let bits): return try bits.bytes(text)
        case .ownType(let type): return try type.keptChange(text, own: nil, locale: locale)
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

    /// Only numbers and own types calculate: "+5" is a text like any other. Bits need `own`: the others in their bytes go back as they were.
    static func change(_ text: String, own: [UInt8]?, kind: KeptKind, show: KeptShow, locale: Locale, stops: Bool = false) throws(KeptMiss) -> [UInt8] {
        if case .bits = kind {
            let new = try bytes(text, kind: kind, show: show, locale: locale)
            guard let own, own.count == new.count else { throw .notRead }
            return kind.joined(new, over: own)
        }
        if case .ownType(let type) = kind { return try type.keptChange(text, own: own, locale: locale) }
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
