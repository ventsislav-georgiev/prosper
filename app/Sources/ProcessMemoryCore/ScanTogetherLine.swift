import Foundation

/// #3435: several values as one line of text, to be typed, kept and read back. Words with blanks between them, capitals or
/// not; the values stand in their order, the other words anywhere:
///
///     BA:4              the place is a multiple of 4; 4 when it is not said
///     BS:64             all within 64 bytes; when it is not said, right behind each other
///     OOO:A  OOO:U      in any order, numbers at multiples of their size (A) or anywhere (U)
///     1: 2: 4: 8: F: D: a whole number of so many bytes, a float, a double:
///                       4:100  4:-5  4:0x1F  F:1.5   4:* or 4: any   4:=1 the same as the first value
///     4R:0-500          from the one to the other; 4R:-5--1
///     S:'abc'  SU:'abc' a text in UTF-8 or UTF-16, small and capital letters alike; SX: and SUX: exactly as typed
///     B:'48 8B ?? 05'   bytes
///     W:8               8 bytes that do not matter
///
/// A quote in a text is typed twice. A P behind the word of a value marks it: FP:1.5.
extension ScanTogether {
    public var line: String {
        var words = ["BA:\(step)", "BS:\(stretch)"]
        switch order {
        case .given: break
        case .fitting: words.append("OOO:A")
        case .any: words.append("OOO:U")
        }
        for value in values {
            let mark = value.isPicked ? "P:" : ":"
            let word = switch value.what {
            case .number(let kind, let text): kind.rawValue + mark + text
            case .range(let kind, let low, let high): kind.rawValue + "R" + mark + low + "-" + high
            case .any(let kind): kind.rawValue + mark + "*"
            case .same(let kind, let other): kind.rawValue + mark + "=\(other + 1)"
            case .text(let text, let form, let ignoresCase):
                (form == .utf8 ? "S" : "SU") + (ignoresCase ? "" : "X") + mark + Self.quoted(text)
            case .bytes(let text): "B" + mark + Self.quoted(text)
            case .gap(let count): "W" + mark + "\(count)"
            }
            words.append(word)
        }
        return words.joined(separator: " ")
    }

    // By scalars: a quote with an accent behind it is one character, and still a quote.
    private static func quoted(_ text: String) -> String {
        var out = String.UnicodeScalarView("'".unicodeScalars)
        for scalar in text.unicodeScalars {
            out.append(scalar)
            if scalar == "'" { out.append(scalar) }
        }
        out.append("'")
        return String(out)
    }

    public init(line: String) throws(TogetherFault) {
        guard line.utf8.count <= Self.longestLine else { throw TogetherFault(.tooLong(limit: Self.longestLine)) }
        var reader = LineReader(line), values: [Value] = [], numbers: [Int] = [], order: Order?, stretch: Int?, step: Int?
        while let word = try reader.next() {
            func fault(_ reason: TogetherFault.Reason) -> TogetherFault { TogetherFault(reason, at: word.number) }
            switch word.head {
            case "BA":
                if step != nil { throw fault(.twice) }
                guard let typed = word.count else { throw fault(.badStep(limit: Self.mostStep)) }
                step = typed
            case "BS":
                if stretch != nil { throw fault(.twice) }
                guard let typed = word.count else { throw fault(.stretchTooLong(limit: Self.mostStretch)) }
                stretch = typed
            case "OOO":
                if order != nil { throw fault(.twice) }
                switch word.isQuoted ? "" : word.value.uppercased() {
                case "A": order = .fitting
                case "U": order = .any
                default: throw fault(.unknownWord)
                }
            default:
                // Said here and not after the last word: no list grows beyond it.
                if values.count == Self.mostValues { throw fault(.tooManyValues(limit: Self.mostValues)) }
                numbers.append(word.number)
                do throws(TogetherFault.Failure) { values.append(try Self.value(word)) } catch { throw fault(error.reason) }
            }
        }
        do throws(TogetherFault) { self = try ScanTogether(values, order: order ?? .given, stretch: stretch, step: step ?? 4) } catch {
            // Of a value: the word it was.
            throw TogetherFault(error.reason, at: error.at.map { numbers[$0 - 1] })
        }
    }

    private static func value(_ word: LineReader.Word) throws(TogetherFault.Failure) -> Value {
        var head = word.head[...], isPicked = false, isRange = false
        // No word is a P or an R alone.
        while head.count > 1, let last = head.last, last == "P" && !isPicked || last == "R" && !isRange {
            if last == "P" { isPicked = true } else { isRange = true }
            head.removeLast()
        }
        func made(_ what: What) -> Value { Value(what, isPicked: isPicked) }
        if let kind = Kind(rawValue: String(head)), !word.isQuoted {
            if isRange {
                guard let (low, high) = split(word.value, kind) else { throw .init(.notRange) }
                return made(.range(kind, low, high))
            }
            if word.value.isEmpty || word.value == "*" { return made(.any(kind)) }
            guard word.value.first == "=" else { return made(.number(kind, word.value)) }
            guard let other = Int(word.value.dropFirst()), (1...mostValues).contains(other) else { throw .init(.nothingBefore) }
            return made(.same(kind, as: other - 1))
        }
        if isRange { throw .init(.unknownWord) }
        switch head {
        case "S" where word.isQuoted: return made(.text(word.value, .utf8, ignoresCase: true))
        case "SX" where word.isQuoted: return made(.text(word.value, .utf8, ignoresCase: false))
        case "SU" where word.isQuoted: return made(.text(word.value, .utf16, ignoresCase: true))
        case "SUX" where word.isQuoted: return made(.text(word.value, .utf16, ignoresCase: false))
        case "B": return made(.bytes(word.value))
        case "W":
            guard let count = word.count else { throw .init(.badGap(limit: mostStretch)) }
            return made(.gap(count))
        default: throw .init(.unknownWord)
        }
    }

    /// At the first minus with a number on both sides: one may stand before a number and in its exponent too.
    private static func split(_ text: String, _ kind: Kind) -> (String, String)? {
        for at in text.indices where text[at] == "-" {
            let low = String(text[..<at]), high = String(text[text.index(after: at)...])
            if isNumber(low, kind), isNumber(high, kind) { return (low, high) }
        }
        return nil
    }
}

/// The words of a line, from the front.
private struct LineReader {
    struct Word {
        let number: Int
        /// In capitals, without the colon.
        let head: String
        /// Without the quotes around it.
        let value: String
        let isQuoted: Bool

        /// Digits only, and few enough for any number.
        var count: Int? {
            guard !isQuoted, !value.isEmpty, value.utf8.count <= 9, value.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
            return Int(value)
        }
    }

    private let scalars: [Unicode.Scalar]
    private var at = 0, number = 0

    init(_ line: String) { scalars = Array(line.unicodeScalars) }

    private var isAtBlank: Bool { at == scalars.count || scalars[at].properties.isWhitespace }

    mutating func next() throws(TogetherFault) -> Word? {
        while at < scalars.count, isAtBlank { at += 1 }
        if at == scalars.count { return nil }
        number += 1
        var head = String.UnicodeScalarView(), value = String.UnicodeScalarView()
        while !isAtBlank, scalars[at] != ":" {
            head.append(scalars[at])
            at += 1
        }
        if isAtBlank { throw TogetherFault(.unknownWord, at: number) }
        at += 1
        let isQuoted = !isAtBlank && scalars[at] == "'"
        if isQuoted {
            at += 1
            while true {
                guard at < scalars.count else { throw TogetherFault(.unfinished, at: number) }
                let scalar = scalars[at]
                at += 1
                if scalar == "'" {
                    guard at < scalars.count, scalars[at] == "'" else { break }
                    at += 1
                }
                value.append(scalar)
            }
            // Something right behind the quote.
            if !isAtBlank { throw TogetherFault(.unknownWord, at: number) }
        } else {
            while !isAtBlank {
                value.append(scalars[at])
                at += 1
            }
        }
        return Word(number: number, head: String(head).uppercased(), value: String(value), isQuoted: isQuoted)
    }
}
