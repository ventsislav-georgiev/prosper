import Foundation

/// #3376: a way to show bytes as numbers. All numbers are read lowest byte first, as they lie in the memory of a Mac.
public enum ByteWay: String, CaseIterable, Sendable {
    case hex1, hex2, hex4, hex8, signed1, signed2, signed4, signed8, unsigned1, unsigned2, unsigned4, unsigned8, float, double

    public var type: ValueType {
        switch self {
        case .hex1, .unsigned1: .uint8
        case .hex2, .unsigned2: .uint16
        case .hex4, .unsigned4: .uint32
        case .hex8, .unsigned8: .uint64
        case .signed1: .int8
        case .signed2: .int16
        case .signed4: .int32
        case .signed8: .int64
        case .float: .float
        case .double: .double
        }
    }

    public var isHex: Bool {
        switch self {
        case .hex1, .hex2, .hex4, .hex8: true
        default: false
        }
    }

    /// Bytes of one number: 1, 2, 4 or 8.
    public var size: Int { type.size }

    /// Characters of the longest text it can give.
    public var width: Int {
        switch self {
        case .hex1, .hex2, .hex4, .hex8: size * 2
        case .signed1: 4
        case .signed2: 6
        case .signed4: 11
        case .signed8, .unsigned8: 20
        case .unsigned1: 3
        case .unsigned2: 5
        case .unsigned4: 10
        case .float: 15     // -1.17549435e-38
        case .double: 24    // -2.2250738585072014e-308
        }
    }

    public var title: String {
        let bytes = size == 1 ? "1 byte" : "\(size) bytes"
        if isHex { return "Hex, \(bytes)" }
        if type.isDecimal { return "Decimal, \(bytes)" }
        return "\(rawValue.hasPrefix("un") ? "Unsigned" : "Signed"), \(bytes)"
    }

    /// Nil when it is not exactly one number. Hex in full width, without a mark in front.
    public func text(_ bytes: [UInt8], locale: Locale) -> String? {
        let text = KeptValue.text(bytes, kind: type, hex: isHex, locale: locale)
        return isHex ? text.map { String($0.dropFirst(2)) } : text
    }
}

/// How the text column reads the bytes.
public enum ByteCode: String, CaseIterable, Sendable {
    case ascii, utf8, utf16, windowsLatin, macRoman

    public var title: String {
        switch self {
        case .ascii: "ASCII"
        case .utf8: "UTF-8"
        case .utf16: "UTF-16"
        case .windowsLatin: "Windows Latin"
        case .macRoman: "Mac Roman"
        }
    }

    /// What stands at one address. It depends on the bytes next to it only, so it is the same wherever the view begins.
    public func sign(at address: UInt64, in seen: SeenBytes) -> ByteSign {
        let byte: UInt8
        switch seen[address] {
        case .late: return .late
        case .hole: return .hole
        case .value(let value): byte = value
        }
        switch self {
        case .ascii: return byte < 0x80 ? Self.sign(Unicode.Scalar(byte), 1) : .none
        case .windowsLatin: return Self.windowsLatinSigns[Int(byte)]
        case .macRoman: return Self.macRomanSigns[Int(byte)]
        case .utf8:
            if let (scalar, length) = Self.scalar8(at: address, in: seen) { return Self.sign(scalar, length) }
            let isPart = (1...3).contains { back in
                guard address >= UInt64(back) else { return false }
                return Self.scalar8(at: address - UInt64(back), in: seen).map { $0.length > back } ?? false
            }
            return isPart ? .part : .none
        case .utf16:
            let start = address & ~1
            if let (scalar, length) = Self.scalar16(at: start, in: seen) { return start == address ? Self.sign(scalar, length) : .part }
            // The second half of a pair.
            if start >= 2, let (_, length) = Self.scalar16(at: start - 2, in: seen), length == 4 { return .part }
            return .none
        }
    }

    private static func sign(_ scalar: Unicode.Scalar, _ length: Int) -> ByteSign {
        switch scalar.properties.generalCategory {
        case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator: length > 1 ? .strange(length: length) : .none
        default: .text(String(scalar), length: length)
        }
    }

    private static func value(_ address: UInt64, _ add: UInt64, _ seen: SeenBytes) -> UInt8? {
        let (sum, over) = address.addingReportingOverflow(add)
        guard !over, case .value(let byte) = seen[sum] else { return nil }
        return byte
    }

    private static func scalar8(at address: UInt64, in seen: SeenBytes) -> (scalar: Unicode.Scalar, length: Int)? {
        guard let first = value(address, 0, seen) else { return nil }
        let length: Int
        switch first {
        case ..<0x80: length = 1
        case 0xC2...0xDF: length = 2
        case 0xE0...0xEF: length = 3
        case 0xF0...0xF4: length = 4
        default: return nil
        }
        var bytes = [first]
        for add in 1..<length {
            guard let next = value(address, UInt64(add), seen) else { return nil }
            bytes.append(next)
        }
        // Refuses too long forms, halves of pairs and what lies over the last character.
        guard let text = String(bytes: bytes, encoding: .utf8), let scalar = text.unicodeScalars.first,
              text.unicodeScalars.count == 1 else { return nil }
        return (scalar, length)
    }

    private static func scalar16(at address: UInt64, in seen: SeenBytes) -> (scalar: Unicode.Scalar, length: Int)? {
        func unit(_ add: UInt64) -> UInt16? {
            guard let low = value(address, add, seen), let high = value(address, add + 1, seen) else { return nil }
            return UInt16(high) << 8 | UInt16(low)
        }
        guard let first = unit(0) else { return nil }
        if let scalar = Unicode.Scalar(first) { return (scalar, 2) }
        guard UTF16.isLeadSurrogate(first), let second = unit(2), UTF16.isTrailSurrogate(second) else { return nil }
        let number = 0x1_0000 + ((UInt32(first) - 0xD800) << 10) + (UInt32(second) - 0xDC00)
        return Unicode.Scalar(number).map { ($0, 4) }
    }

    private static let windowsLatinSigns = signs(.windowsCP1252), macRomanSigns = signs(.macOSRoman)
    private static func signs(_ encoding: String.Encoding) -> [ByteSign] {
        (UInt8.min...UInt8.max).map { byte in
            guard let scalar = String(bytes: [byte], encoding: encoding)?.unicodeScalars.first else { return .none }
            return sign(scalar, 1)
        }
    }
}

/// One place of the text column.
public enum ByteSign: Equatable, Sendable {
    /// A character that begins here and takes `length` bytes.
    case text(String, length: Int)
    /// A character that begins here and has no picture: a control sign of several bytes.
    case strange(length: Int)
    /// It belongs to the character before it.
    case part
    /// No character.
    case none
    /// Cannot be read.
    case hole
    /// Not read yet.
    case late

    /// An accent that stands alone gets a ring, or it would be drawn over its neighbour.
    public var shown: String {
        switch self {
        case .text(let text, _):
            switch text.unicodeScalars.first?.properties.generalCategory {
            case .nonspacingMark, .enclosingMark, .spacingMark: return "\u{25CC}" + text
            default: return text
            }
        case .strange, .none: return "."
        case .hole: return "?"
        case .part, .late: return ""
        }
    }

    /// As it is copied: an accent joins the letter before it again.
    var copied: String { if case .text(let text, _) = self { text } else { shown } }
}
