import Foundation

/// Why a text is no bytes. Without the text itself.
public enum BytePasteFault: Error, Equatable, Sendable {
    case empty
    /// This word, counted from 1, is no byte or no number of this kind.
    case word(Int)
    case tooLong
}

/// #3376: bytes as copied text, and such a text as bytes again. A hole is "??" and comes back as nil.
public enum ByteCopy {
    public enum Form: CaseIterable, Sendable { case hex, numbers, text }

    /// `SeenBytes.limit` bytes at most. The rows are those of the view. Between two bytes stands a space, between two
    /// numbers a tab. `sign`: how a place of the text column is written; nil: as it is copied.
    public static func text(_ wanted: ClosedRange<UInt64>, as form: Form, code: ByteCode, layout: ByteLayout, seen: SeenBytes, locale: Locale,
                            sign: ((ByteSign) -> String)? = nil) -> String {
        let low = layout.inside(wanted.lowerBound), high = layout.inside(wanted.upperBound)
        let range = low...low + min(high - low, UInt64(SeenBytes.limit - 1))
        if form == .text { return signs(range, code, seen, sign ?? \.copied) }
        let isBytes = form == .hex || layout.way == .hex1
        let rows = isBytes ? ByteLayout(span: range, way: .hex1, length: layout.length)
            : ByteLayout(span: layout.number(at: range.lowerBound).lowerBound...layout.number(at: range.upperBound).upperBound, way: layout.way, length: layout.length)
        return (0...rows.lastRow).map { number in
            let row = rows.row(number)
            return (0..<rows.numbers).filter { ($0 + 1) * rows.way.size > row.lead && $0 * rows.way.size < row.lead + row.count }.map {
                let text = rows.text($0, of: row, in: seen, locale: locale)
                return text.isEmpty ? "??" : text
            }.joined(separator: isBytes ? " " : "\t")
        }.joined(separator: "\n")
    }

    /// As in the text column; a character that the range cuts is a dot for each byte that is left of it.
    private static func signs(_ range: ClosedRange<UInt64>, _ code: ByteCode, _ seen: SeenBytes, _ sign: (ByteSign) -> String) -> String {
        let own = seen.over(range)
        return own.bytes.indices.map { sign(code.sign(at: range.lowerBound + UInt64($0), in: own)) }.joined()
    }

    /// Bytes in hex: pairs of digits, together or apart, "0x" in front allowed.
    public static func bytes(hex text: String) throws(BytePasteFault) -> [UInt8?] {
        var result: [UInt8?] = []
        for (index, word) in words(text).enumerated() {
            var digits = Array(word.utf8)
            if digits.count > 2, digits[0] == UInt8(ascii: "0"), digits[1] | 0x20 == UInt8(ascii: "x") { digits.removeFirst(2) }
            guard digits.count.isMultiple(of: 2) || digits.count == 1 else { throw .word(index + 1) }
            if digits.count == 1 { digits.insert(UInt8(ascii: "0"), at: 0) }
            guard result.count + digits.count / 2 <= SeenBytes.limit else { throw .tooLong }
            for at in stride(from: 0, to: digits.count, by: 2) {
                if digits[at] == UInt8(ascii: "?"), digits[at + 1] == UInt8(ascii: "?") { result.append(nil); continue }
                guard let high = digit(digits[at]), let low = digit(digits[at + 1]) else { throw .word(index + 1) }
                result.append(high << 4 | low)
            }
        }
        guard !result.isEmpty else { throw .empty }
        return result
    }

    /// Numbers of one way, as they are copied.
    public static func bytes(numbers text: String, way: ByteWay, locale: Locale) throws(BytePasteFault) -> [UInt8?] {
        var result: [UInt8?] = [], all = words(text)[...], index = 0
        while var word = all.popFirst().map({ String($0) }) {
            index += 1
            // The one text with a space in it: "NaN 0x7F800001".
            if way.type.isDecimal, word.lowercased() == "nan", let bits = all.first, bits.lowercased().hasPrefix("0x") {
                word += " " + bits
                all.removeFirst()
            }
            guard result.count + way.size <= SeenBytes.limit else { throw .tooLong }
            if word == "??" { result += [UInt8?](repeating: nil, count: way.size); continue }
            if way.isHex, !word.lowercased().hasPrefix("0x") { word = "0x" + word }
            do throws(KeptMiss) {
                result += try KeptValue.bytes(word, kind: way.type, hex: way.isHex, locale: locale).map(Optional.some)
            } catch { throw .word(index) }
        }
        guard !result.isEmpty else { throw .empty }
        return result
    }

    /// Nil when the code has no such character. UTF-16 stands lowest byte first, without a mark in front.
    public static func bytes(text: String, code: ByteCode) -> [UInt8]? {
        let encoding: String.Encoding = switch code {
        case .ascii: .ascii
        case .utf8: .utf8
        case .utf16: .utf16LittleEndian
        case .windowsLatin: .windowsCP1252
        case .macRoman: .macOSRoman
        }
        return text.data(using: encoding).map { Array($0) }
    }

    private static func words(_ text: String) -> [Substring] { text.split(whereSeparator: \.isWhitespace) }
    private static func digit(_ sign: UInt8) -> UInt8? {
        switch sign {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): sign - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): sign - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): sign - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}
