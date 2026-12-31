import Foundation

struct AddressToken: Equatable {
    enum Kind: Equatable {
        case word(String)
        /// Without the quotes. An open one goes to the end of the text.
        case quoted(String, isClosed: Bool)
        case register(String)
        case plus, minus, times, dots, bang
        /// Only beside quotes; other dots belong to their word.
        case dot
        case open(isPointer: Bool)
        case close(isPointer: Bool)
    }

    let kind: Kind
    let range: Range<Int>
}

/// The text cut into parts. With a mistake, those before it are there all the same.
struct AddressLexer {
    private(set) var tokens: [AddressToken] = []
    private(set) var mistake: AddressMistake?
    private(set) var steps = 0

    init(_ text: String) {
        let scalars = Array(text.unicodeScalars.prefix(AddressText.lengthLimit + 1))
        guard scalars.count <= AddressText.lengthLimit else {
            mistake = AddressMistake(reason: .tooLong(limit: AddressText.lengthLimit), range: 0..<text.utf16.count)
            return
        }
        var places = [0]
        for scalar in scalars { places.append((places.last ?? 0) + UTF16.width(scalar)) }
        do throws(AddressMistake) { try cut(scalars, places) } catch { mistake = error }
    }

    static func isMinus(_ scalar: Unicode.Scalar) -> Bool { scalar == "-" || scalar == "\u{2212}" }

    static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }

    /// Those that join letters and pictures turn nothing around, and names of files have them.
    private static func isRefusedInQuotes(_ scalar: Unicode.Scalar) -> Bool {
        isHidden(scalar) && scalar != "\u{200C}" && scalar != "\u{200D}"
    }

    private static let signs = Set("\"[]()+*!\u{D7}\u{F7}".unicodeScalars)

    private mutating func cut(_ scalars: [Unicode.Scalar], _ places: [Int]) throws(AddressMistake) {
        var at = 0
        func isDots(_ index: Int) -> Bool { index + 1 < scalars.count && scalars[index] == "." && scalars[index + 1] == "." }
        func endsWord(_ index: Int) -> Bool {
            let scalar = scalars[index]
            return scalar.properties.isWhitespace || Self.isMinus(scalar) || Self.signs.contains(scalar) || Self.isHidden(scalar)
                || isDots(index)
        }
        while at < scalars.count {
            let from = at, scalar = scalars[at]
            steps += 1
            at += 1
            if scalar.properties.isWhitespace { continue }
            var kind: AddressToken.Kind
            switch scalar {
            case "+": kind = .plus
            case "*": kind = .times
            case "!": kind = .bang
            case "[", "(": kind = .open(isPointer: scalar == "[")
            case "]", ")": kind = .close(isPointer: scalar == "]")
            case _ where Self.isMinus(scalar): kind = .minus
            case "\u{D7}", "\u{F7}": throw AddressMistake(reason: .noSuchSign, range: places[from]..<places[at])
            case _ where Self.isHidden(scalar): throw AddressMistake(reason: .hiddenSign, range: places[from]..<places[at])
            case _ where isDots(from):
                kind = .dots
                at += 1
            case ".":
                if case .quoted? = tokens.last?.kind, tokens.last?.range.upperBound == places[from] { kind = .dot } else { fallthrough }
            case "@":
                while at < scalars.count, !endsWord(at) { (at, steps) = (at + 1, steps + 1) }
                let word = String(String.UnicodeScalarView(scalars[from..<at]))
                kind = scalar == "@" ? .register(String(word.unicodeScalars.dropFirst()).lowercased()) : .word(word)
            case "\"":
                var name = String.UnicodeScalarView(), isClosed = false
                while at < scalars.count, !isClosed {
                    steps += 1
                    if scalars[at] != "\"" {
                        guard !Self.isRefusedInQuotes(scalars[at]) else {
                            throw AddressMistake(reason: .hiddenSign, range: places[at]..<places[at + 1])
                        }
                        name.append(scalars[at])
                    } else if at + 1 < scalars.count, scalars[at + 1] == "\"" {
                        name.append("\"")
                        at += 1
                    } else {
                        isClosed = true
                    }
                    at += 1
                }
                kind = .quoted(String(name), isClosed: isClosed)
            default:
                while at < scalars.count, !endsWord(at) { (at, steps) = (at + 1, steps + 1) }
                // `libfoo."a name"`: the last dot is the one between the two.
                let isJoined = at < scalars.count && scalars[at] == "\"" && at - from > 1 && scalars[at - 1] == "."
                if isJoined { at -= 1 }
                kind = .word(String(String.UnicodeScalarView(scalars[from..<at])))
                if isJoined {
                    tokens.append(AddressToken(kind: kind, range: places[from]..<places[at]))
                    at += 1
                    tokens.append(AddressToken(kind: .dot, range: places[at - 1]..<places[at]))
                    continue
                }
            }
            tokens.append(AddressToken(kind: kind, range: places[from]..<places[at]))
            if case .quoted(_, isClosed: false) = kind {
                throw AddressMistake(reason: .openQuote, range: places[from]..<places[at])
            }
        }
    }
}
