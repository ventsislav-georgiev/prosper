import ProsperControl
import ProsperEngineKernel

/// Text from outside, of a page, an app or an agent, before the person or an agent sees it.
package enum BlockWords {
    package static let noteLimit = 200

    /// Random, so that an agent cannot guess the one of an ask it did not get.
    package static func newID() -> String { "p-" + String((0..<6).compactMap { _ in "abcdefghijklmnopqrstuvwxyz0123456789".randomElement() }) }

    /// Every line end becomes "\n", a tab four spaces and any other white space one; then the tree's rule for outside text.
    package static func cleaned(_ raw: String) -> String {
        var plain = String.UnicodeScalarView(), last: Unicode.Scalar?
        for u in raw.unicodeScalars {
            switch u {
            case "\n": if last != "\r" { plain.append("\n") }
            case "\r", "\u{0B}", "\u{0C}", "\u{85}", "\u{2028}", "\u{2029}": plain.append("\n")
            case "\t": plain.append(contentsOf: "    ".unicodeScalars)
            default: plain.append(u.properties.isWhitespace ? " " : u)
            }
            last = u
        }
        var work = OutsideText.Work(), lines: [Substring] = []
        for line in OutsideText.clean(String(plain), newlines: true, work: &work).split(separator: "\n", omittingEmptySubsequences: false) {
            let isBlank = line.allSatisfy { $0 == " " }
            if isBlank, lines.last?.isEmpty ?? true { continue }
            lines.append(isBlank ? "" : line)
        }
        if lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    /// In one line; too long is refused, so that the agent knows what the person reads.
    package static func note(_ raw: String) throws -> String {
        let note = cleaned(raw).split { $0 == " " || $0 == "\n" }.joined(separator: " ")
        if note.isEmpty { throw ControlError("the note is empty: say in a few words what the person should see or do there", code: "invalid") }
        if note.count > noteLimit { throw ControlError("the note is longer than \(noteLimit) characters", code: "too_large") }
        return note
    }
}
