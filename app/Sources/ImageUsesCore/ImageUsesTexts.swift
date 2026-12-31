import Foundation

public enum ImageTextCoding: UInt32, CaseIterable, Sendable { case ascii, utf8, utf16 }

/// What counts as a text.
enum ImageUsesTexts {
    /// Letters and their coding; nil when a part of it is no text. In code points, not in what a person takes for a letter.
    static func measure(_ bytes: UnsafeRawBufferPointer) -> (letters: Int, coding: ImageTextCoding)? {
        var at = 0, letters = 0, isPlain = true
        let count = bytes.count
        while at < count {
            let first = bytes[at]
            letters += 1
            if first < 0x80 {
                guard first >= 0x20 ? first != 0x7F : (7...13).contains(first) || first == 27 else { return nil }
                at += 1
                continue
            }
            isPlain = false
            let more = first >= 0xC2 && first < 0xE0 ? 1 : first >= 0xE0 && first < 0xF0 ? 2 : first >= 0xF0 && first < 0xF5 ? 3 : 0
            guard more > 0, at + more < count else { return nil }
            var value = UInt32(first) & (0x3F >> UInt32(more))
            for step in 1...more {
                let byte = bytes[at + step]
                guard byte & 0xC0 == 0x80 else { return nil }
                value = value << 6 | UInt32(byte & 0x3F)
            }
            // Not longer than it need be, and a sign that there is.
            guard value >= (more == 1 ? 0xA0 : more == 2 ? 0x800 : 0x1_0000), let sign = Unicode.Scalar(value), isSign(sign) else { return nil }
            at += more + 1
        }
        return (letters, isPlain ? .ascii : .utf8)
    }

    private static func isSign(_ sign: Unicode.Scalar) -> Bool {
        switch sign.properties.generalCategory {
        case .unassigned, .control, .surrogate: false
        default: true
        }
    }

    /// `units` are of 16 bits. At a place that only something points to, most of them must be of the Latin letters: any two
    /// bytes are a sign of some script.
    static func measureWide(_ bytes: UnsafeRawBufferPointer, isSure: Bool) -> Int? {
        var at = 0, letters = 0, latin = 0
        func unit(_ at: Int) -> UInt32 { UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8 }
        while at + 1 < bytes.count {
            var value = unit(at)
            at += 2
            if value & 0xFC00 == 0xD800 {
                guard at + 1 < bytes.count, unit(at) & 0xFC00 == 0xDC00 else { return nil }
                value = 0x1_0000 + (value & 0x3FF) << 10 + unit(at) & 0x3FF
                at += 2
            }
            guard value >= 0x20 || (7...13).contains(value), value != 0x7F, let sign = Unicode.Scalar(value),
                  value < 0x7F || isSign(sign) else { return nil }
            letters += 1
            if value < 0x250 { latin += 1 }
        }
        return isSure || latin * 2 > letters ? letters : nil
    }

    /// The text that begins at `from` and ends with a nought before `bytes` do. `isLong`: it goes on behind the longest.
    static func pointed(_ bytes: UnsafeRawBufferPointer, from: Int, shortest: Int, isEven: Bool) -> (length: Int, coding: ImageTextCoding, isLong: Bool)? {
        let most = min(bytes.count, from + ImageUsesLimit.pointedText + 2)
        var end = from
        while end < most, bytes[end] != 0 { end += 1 }
        if end > from, let (letters, coding) = measure(UnsafeRawBufferPointer(rebasing: bytes[from..<end])), letters >= shortest {
            if end < most { return (end - from, coding, false) }
            return end - from > ImageUsesLimit.pointedText ? (0, coding, true) : nil
        }
        guard isEven else { return nil }
        end = from
        while end + 1 < most, bytes[end] != 0 || bytes[end + 1] != 0 { end += 2 }
        guard end + 1 < most, end > from, let letters = measureWide(UnsafeRawBufferPointer(rebasing: bytes[from..<end]), isSure: false),
              letters >= shortest else { return nil }
        return (end - from, .utf16, false)
    }
}
