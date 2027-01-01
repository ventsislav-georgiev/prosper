import Foundation
import ProsperEngineKernel

/// #3574: where a text has signs that cannot be seen or that turn the line: what a person reads is then not what runs.
struct ProcessLabScriptsUnseen: Equatable, Sendable {
    /// The first line with one, from 0, and how many more lines have some.
    let line: Int, more: Int
    /// A text with more signs than this is looked at beside the main thread.
    static let mostAtOnce = 20_000

    var words: String {
        let first = "Line \(line + 1) has signs that cannot be seen."
        return more == 0 ? first : first + (more == 1 ? " So has 1 more line." : " So have \(more) more lines.")
    }

    /// nil: every sign can be seen. The lines are counted as the editor counts them.
    static func find(_ text: [unichar]) -> Self? {
        var at = 0, line = 0, first: Int?, last = -1, count = 0, before: Unicode.Scalar?
        while at < text.count {
            let sign = text[at]
            if sign >= 0x20 && sign < 0x7F || sign == 9 {
                (before, at) = (Unicode.Scalar(sign), at + 1)
                continue
            }
            if sign == 10 || sign == 13 {
                at += sign == 13 && at + 1 < text.count && text[at + 1] == 10 ? 2 : 1
                (before, line) = (nil, line + 1)
                continue
            }
            // Half a sign counts as one that cannot be seen.
            let now = scalar(text, at), next = at + (now.map { $0.value > 0xFFFF ? 2 : 1 } ?? 1)
            if now?.value == 0x1F3F4, let flag = flags.first(where: { text[next...].starts(with: $0) }) {
                (before, at) = (nil, next + flag.count)
                continue
            }
            if now.map({ OutsideText.isUnseen($0) && !isOfEmoji($0, before, scalar(text, next)) }) ?? true {
                if first == nil { first = line }
                if last != line { (last, count) = (line, count + 1) }
            }
            // Here the editor begins a line, and the language does not.
            if sign == 0x85 || sign == 0x2028 || sign == 0x2029 { line += 1 }
            (before, at) = (now, next)
        }
        return first.map { Self(line: $0, more: count - 1) }
    }

    private static func scalar(_ text: [unichar], _ place: Int) -> Unicode.Scalar? {
        guard place < text.count else { return nil }
        let one = UInt32(text[place])
        guard 0xD800..<0xDC00 ~= one, place + 1 < text.count, 0xDC00..<0xE000 ~= UInt32(text[place + 1]) else { return Unicode.Scalar(one) }
        return Unicode.Scalar(0x10000 + (one - 0xD800) << 10 + UInt32(text[place + 1]) - 0xDC00)
    }

    /// Behind a black flag: the signs, not seen alone, that make it the flag of England, Scotland or Wales.
    private static let flags: [[unichar]] = ["gbeng", "gbsct", "gbwls"].map { $0.utf16.flatMap { [0xDB40, 0xDC00 + $0] } + [0xDB40, 0xDC7F] }

    /// OutsideText takes each sign alone. In an emoji one of them chooses its look, and another joins two to one picture.
    private static func isOfEmoji(_ sign: Unicode.Scalar, _ before: Unicode.Scalar?, _ next: Unicode.Scalar?) -> Bool {
        guard let before else { return false }
        func isPicture(_ one: Unicode.Scalar) -> Bool { one.value > 0x7F && one.properties.isEmoji }
        switch sign.value {
        case 0xFE0E, 0xFE0F: return isPicture(before) || before.properties.isEmoji && next?.value == 0x20E3
        case 0x200D: return (isPicture(before) || before.value == 0xFE0F) && next.map(isPicture) == true
        default: return false
        }
    }
}
